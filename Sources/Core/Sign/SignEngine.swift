import Foundation

/// 签名引擎。不关心证书从哪来，只认 CertBundle。
///
/// 流程：解包 → 清旧签名 → 定 Bundle ID 改 Info.plist → 生成 entitlements
///      → zsign 签名 → 重打包 → 交给调用方做安装服务
final class SignEngine: @unchecked Sendable {

    struct Result {
        var ipaURL: URL
        var bundleID: String
        var displayName: String
        var version: String
    }

    private let workRoot: URL     // 临时目录，每任务用完即删
    private let outputDir: URL    // 成品目录，持久保留

    init(workRoot: URL, outputDir: URL? = nil) {
        self.workRoot = workRoot
        self.outputDir = outputDir ?? workRoot.deletingLastPathComponent()
            .appendingPathComponent("Signed", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: self.outputDir, withIntermediateDirectories: true)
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
        guard let info = (try? PropertyListSerialization.propertyList(
            from: infoData, options: [], format: nil)) as? [String: Any] else {
            throw ZipError.badArchive("Info.plist 解析失败")
        }
        let originalBundleID = info["CFBundleIdentifier"] as? String ?? ""
        let executableName = info["CFBundleExecutable"] as? String ?? appName
        let version = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let originalName = info["CFBundleDisplayName"] as? String
            ?? (info["CFBundleName"] as? String) ?? appName

        // 4. 定 Bundle ID
        //
        // 需要改 Bundle ID 时**不要**在这里直接改 Info.plist：zsign 的
        // ModifyBundleInfo 会把「调用时 Info.plist 里的值」当作旧 ID，再去改
        // PlugIns/*.appex 的 Bundle ID 前缀。如果 Swift 先改了，zsign 看到的
        // 旧 ID == 新 ID，appex 前缀就改不动。所以统一交给 zsign 改。
        let finalBundleID = EntitlementsBuilder.resolveBundleID(
            original: originalBundleID,
            provisionEntitlements: cert.entitlements,
            userSpecified: bundleIDOverride,
            isInHouse: cert.isInHouse
        )
        let bundleIDForZSign: String? = (finalBundleID != originalBundleID) ? finalBundleID : nil

        // 5. entitlements（必须从描述文件派生）
        progress("生成 entitlements…", 0.25)
        let entsDict = EntitlementsBuilder.build(
            from: cert.entitlements,
            teamID: cert.teamID,
            bundleID: finalBundleID,
            kind: cert.kind,
            isInHouse: cert.isInHouse
        )
        let entsPath = jobDir.appendingPathComponent("entitlements.plist")
        try EntitlementsBuilder.write(entsDict, to: entsPath)

        // 5.1 自检：签名 entitlements 与描述文件必须"该一致的都一致"
        let entProblems = EntitlementsBuilder.validate(signed: entsDict, provision: cert.entitlements)
        if !entProblems.isEmpty {
            throw ZipError.badArchive(
                "entitlements 自检未通过（装上会报「无法验证 App」）：\n"
                + entProblems.joined(separator: "\n")
            )
        }

        // 6. 可执行权限修正 + 给嵌套 bundle 铺描述文件
        try IPAArchive.fixExecutablePermissions(in: appDir, executableName: executableName)

        // 6.1 嵌套 appex / xpc / 嵌套 .app 也必须有自己的 embedded.mobileprovision。
        //     对齐全能签成功包的结论：zsign 的单证书路径只给主 App 写描述文件，
        //     不写嵌套 bundle；缺了它 iOS 校验 appex 签名直接失败。
        try IPAArchive.installProvision(
            profile: certDir.appendingPathComponent(cert.profileFileName),
            in: appDir
        )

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
            entitlementsPath: entsPath.path,
            bundleID: bundleIDForZSign
        )

        // 8. 重打包到成品目录（不能写在 jobDir，否则被 defer 删掉）
        progress("重新打包…", 0.75)
        let outName = "\(appName)-signed-\(String(jobID.prefix(8))).ipa"
        let outIPA = outputDir.appendingPathComponent(outName)
        try IPAArchive.pack(folder: jobDir, to: outIPA)

        progress("完成", 1.0)

        return Result(
            ipaURL: outIPA,
            bundleID: finalBundleID,
            displayName: displayName ?? originalName,
            version: version
        )
    }
}