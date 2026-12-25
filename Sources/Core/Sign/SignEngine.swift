import Foundation

/// 签名引擎。不关心证书从哪来，只认 CertBundle。
///
/// 流程：
///   1. 解包 IPA
///   2. 清理旧签名
///   3. 算出最终 Bundle ID，改写 Info.plist
///   4. 生成 entitlements.plist（从描述文件取）
///   5. 调 zsign 签 .app 目录
///   6. 重新打包 IPA
///   7. 生成 manifest + 安装链接
final class SignEngine: @unchecked Sendable {

    struct Result {
        var ipaURL: URL
        var bundleID: String
        var displayName: String
        var version: String
        var installURL: String
    }

    private let workRoot: URL

    init(workRoot: URL) {
        self.workRoot = workRoot
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
    }

    func sign(
        ipa: URL,
        cert: CertBundle,
        certDir: URL,
        bundleIDOverride: String?,
        displayName: String?,
        progress: @escaping (String, Double) -> Void
    ) throws -> Result {
        let fm = FileManager.default
        let jobID = UUID().uuidString
        let jobDir = workRoot.appendingPathComponent(jobID, isDirectory: true)
        try fm.createDirectory(at: jobDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: jobDir) }

        // 1. 解包
        progress("正在解包…", 0.05)
        let appDir = try IPAArchive.extract(ipa: ipa, to: jobDir)
        let appName = appDir.deletingPathExtension().lastPathComponent

        // 2. 清旧签名
        progress("清理旧签名…", 0.15)
        try IPAArchive.cleanSignature(in: appDir)

        // 3. 基本信息
        let infoPath = appDir.appendingPathComponent("Info.plist")
        let infoData = try Data(contentsOf: infoPath)
        guard var info = (try? PropertyListSerialization.propertyList(
            from: infoData, options: [], format: nil)) as? [String: Any] else {
            throw ZipError.badArchive("Info.plist 解析失败")
        }
        let originalBundleID = info["CFBundleIdentifier"] as? String ?? ""
        let executableName = info["CFBundleExecutable"] as? String ?? appName
        let version = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let originalName = info["CFBundleDisplayName"] as? String
            ?? (info["CFBundleName"] as? String) ?? appName

        // 4. 定 Bundle ID
        let finalBundleID = EntitlementsBuilder.resolveBundleID(
            original: originalBundleID,
            provisionEntitlements: cert.entitlements,
            userSpecified: bundleIDOverride
        )
        if finalBundleID != originalBundleID {
            info["CFBundleIdentifier"] = finalBundleID
            let newInfo = try PropertyListSerialization.data(
                fromPropertyList: info, format: .binary, options: 0
            )
            try newInfo.write(to: infoPath, options: .atomic)
        }

        // 5. entitlements
        progress("生成 entitlements…", 0.25)
        let entsDict = EntitlementsBuilder.build(
            from: cert.entitlements,
            teamID: cert.teamID,
            bundleID: finalBundleID,
            kind: cert.kind
        )
        let entsPath = jobDir.appendingPathComponent("entitlements.plist")
        try EntitlementsBuilder.write(entsDict, to: entsPath)

        // 6. 权限修正
        try IPAArchive.fixExecutablePermissions(in: appDir, executableName: executableName)

        // 7. 真正签名
        progress("正在签名（zsign）…", 0.35)
        let p12 = certDir.appendingPathComponent(cert.p12FileName)
        let profile = certDir.appendingPathComponent(cert.profileFileName)
        guard fm.fileExists(atPath: p12.path), fm.fileExists(atPath: profile.path) else {
            throw ZipError.badArchive("证书文件丢失")
        }

        try ZSignBridge.signApp(
            atPath: appDir.path,
            p12Path: p12.path,
            p12Password: cert.p12Password,
            provisionPath: profile.path,
            entitlementsPath: entsPath.path
        )

        // 8. 重打包
        progress("重新打包…", 0.75)
        let outIPA = jobDir.appendingPathComponent("\(appName)-signed.ipa")
        try IPAArchive.pack(folder: jobDir, to: outIPA)

        // 9. manifest
        progress("准备安装…", 0.9)
        let finalName = displayName ?? originalName
        progress("完成", 1.0)

        // 注：真实 installURL 由调用方（LocalHTTPServer 启动后）填充
        return Result(
            ipaURL: outIPA,
            bundleID: finalBundleID,
            displayName: finalName,
            version: version,
            installURL: ""
        )
    }
}
