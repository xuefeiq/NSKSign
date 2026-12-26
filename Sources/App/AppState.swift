import Foundation
import SwiftUI
import UIKit

/// 全局状态与业务编排。UI 只调这里，不直接碰证书层/签名层。
@MainActor
final class AppState: ObservableObject, @unchecked Sendable {

    // MARK: 数据

    @Published var certs: [CertBundle] = []
    @Published var signed: [SignedRecord] = []
    @Published var selectedCertID: UUID?

    // MARK: 进程状态

    @Published var busy = false
    @Published var statusText = ""
    @Published var progress: Double = 0
    @Published var errorMessage: String?

    // MARK: 选文件与外部导入（放在全局状态里，切换 Tab / 外部打开都不丢）

    @Published var selectedTab = 0
    @Published var pickedIPA: URL?
    @Published var importPrefillP12: URL?
    @Published var importPrefillProfile: URL?
    @Published var openCertImport = false

    /// 最近一次签名成功的成品，供签名配置页自动弹分享。
    @Published var lastSigned: SignedRecord?

    // MARK: 服务

    private let fm = FileManager.default
    private var certsRoot: URL!
    private var signedRoot: URL!
    private var workRoot: URL!

    private var certStore: CertStore!
    private var signedStore: SignedStore!
    private var signEngine: SignEngine!
    private let http = LocalHTTPServer()

    var selectedCert: CertBundle? {
        certs.first { $0.id == selectedCertID } ?? certs.first
    }

    // MARK: 初始化

    func bootstrap() {
        guard certStore == nil else { return }

        // 统一走 AppPaths：Documents 不可写时自动回退 Caches/tmp，
        // 避免“无法在 Documents 里创建 Inbox/Certs/Signed”导致导入与签名中断。
        certsRoot = AppPaths.certs
        signedRoot = AppPaths.signed
        workRoot = AppPaths.work

        certStore = CertStore(root: certsRoot)
        signedStore = SignedStore(root: signedRoot)
        signEngine = SignEngine(workRoot: workRoot, outputDir: workRoot)

        reload()
    }

    func reload() {
        certs = certStore?.loadAll() ?? []
        signed = signedStore?.loadAll() ?? []
        if selectedCertID == nil || !certs.contains(where: { $0.id == selectedCertID }) {
            selectedCertID = certs.first?.id
        }
    }

    // MARK: 导入证书

    /// 导入 p12 + mobileprovision（不联网）
    func importCertificate(p12: URL, profile: URL, password: String, alias: String) {
        busy = true
        errorMessage = nil
        statusText = "正在校验证书…"

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                // 沙盒外文件先拷进来
                let inbox = FileManager.default.temporaryDirectory
                    .appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: inbox) }

                let localP12 = inbox.appendingPathComponent("cert.p12")
                let localProfile = inbox.appendingPathComponent("profile.mobileprovision")
                try Data(contentsOf: p12).write(to: localP12)
                try Data(contentsOf: profile).write(to: localProfile)

                let provider = ImportedCertProvider(
                    p12URL: localP12,
                    p12Password: password,
                    profileURL: localProfile,
                    alias: alias
                )
                let bundle = try provider.validateForImport()

                var toSave = bundle
                toSave._p12Data = try Data(contentsOf: localP12)
                toSave._profileData = try Data(contentsOf: localProfile)

                let saved = try await MainActor.run { try self.certStore.save(toSave) }

                await MainActor.run {
                    self.busy = false
                    self.statusText = ""
                    self.reload()
                    self.selectedCertID = saved.id
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.statusText = ""
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func deleteCert(_ cert: CertBundle) {
        certStore.delete(cert)
        reload()
    }

    // MARK: 签名

    func sign(ipa: URL, cert: CertBundle, bundleIDOverride: String?, displayName: String?) {
        busy = true
        errorMessage = nil
        progress = 0
        statusText = "准备签名…"

        let certDir = certStore.directory(for: cert)
        // 注意：AppState 是 @MainActor，Task.detached 里不能直接摸 self.signEngine /
        // self.signedStore（会报 main actor-isolated ... cannot be accessed from outside
        // of the actor）。进后台前先在主线程把它们取成局部常量再传进去。
        let engine = signEngine!
        let store = signedStore!
        let localIPA = FileManager.default.temporaryDirectory
            .appendingPathComponent("input-\(UUID().uuidString).ipa")

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                // 拷贝源包（可能是安全作用域外文件）
                try Data(contentsOf: ipa).write(to: localIPA)
                defer { try? FileManager.default.removeItem(at: localIPA) }

                let result = try engine.sign(
                    ipa: localIPA,
                    cert: cert,
                    certDir: certDir,
                    bundleIDOverride: bundleIDOverride,
                    displayName: displayName
                ) { text, p in
                    Task { @MainActor in
                        self.statusText = text
                        self.progress = p
                    }
                }

                let record = try store.adopt(
                    ipa: result.ipaURL,
                    title: result.displayName,
                    bundleID: result.bundleID,
                    version: result.version,
                    certAlias: cert.alias
                )

                await MainActor.run {
                    self.busy = false
                    self.progress = 1
                    self.statusText = "签名完成"
                    self.lastSigned = record
                    self.reload()
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.progress = 0
                    self.statusText = ""
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: 安装

    /// 旧的本地回环安装链接（已验证不可用：itms 由系统 installd 发起，
    /// 其回环不指向 App 沙盒，且跳桌面后本地服务随 App 挂起）。保留作局域网调试参考。
    func makeInstallURL(for record: SignedRecord) -> String? {
        let ipaURL = signedStore.ipaURL(for: record)
        guard fm.fileExists(atPath: ipaURL.path) else {
            errorMessage = "安装包文件已丢失，请重新签名"
            return nil
        }

        if http.port == 0 {
            do {
                try http.start()
            } catch {
                errorMessage = error.localizedDescription
                return nil
            }
        }
        let port = http.port

        let manifestPath = "/\(record.id.uuidString)/manifest.plist"
        let ipaPath = "/\(record.id.uuidString)/app.ipa"

        do {
            let manifest = try ManifestBuilder.make(
                bundleID: record.bundleID,
                version: record.version,
                title: record.title,
                ipaURL: "http://127.0.0.1:\(port)\(ipaPath)"
            )
            http.route(manifestPath) { ("application/xml", manifest) }
            http.route(ipaPath) {
                ("application/octet-stream", (try? Data(contentsOf: ipaURL)) ?? Data())
            }
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }

        let manifestURL = "http://127.0.0.1:\(port)\(manifestPath)"
        return ManifestBuilder.itmsURL(manifestURL: manifestURL)
    }

    /// 公网 R2 一键安装：上传 IPA 与 manifest 到 R2，再用 itms-services 唤起系统安装。
    /// 成功唤起返回 true；未配置 / 上传失败返回 false（错误写入 errorMessage，由根视图弹窗）。
    @discardableResult
    func publishAndInstall(_ record: SignedRecord) async -> Bool {
        let ipaURL = signedStore.ipaURL(for: record)
        guard fm.fileExists(atPath: ipaURL.path) else {
            errorMessage = "安装包文件已丢失，请重新签名"
            return false
        }

        let config = R2ConfigStore.shared
        guard config.isConfigured, let uploader = config.makeUploader() else {
            errorMessage = "还没配置 R2 公网分发，请先到「设置 → 公网安装」填写 Access Key / Secret Key"
            return false
        }

        busy = true
        progress = 0.02
        statusText = "正在上传安装包…"
        errorMessage = nil

        let prefix = "ota/\(record.id.uuidString)"
        let ipaKey = "\(prefix)/app.ipa"
        let manifestKey = "\(prefix)/manifest.plist"

        do {
            try await uploader.uploadFile(
                ipaURL,
                key: ipaKey,
                contentType: "application/octet-stream"
            ) { p in
                Task { @MainActor [weak self] in
                    self?.progress = 0.05 + 0.85 * p
                    self?.statusText = "正在上传安装包 \(Int(p * 100))%"
                }
            }

            progress = 0.92
            statusText = "正在上传安装清单…"

            let version = record.version.isEmpty ? "1.0" : record.version
            guard let ipaPublicURL = config.publicURL(for: ipaKey)?.absoluteString,
                  URL(string: ipaPublicURL) != nil else {
                throw R2Uploader.UploadError(message: "公开域名或安装包地址无效，请检查 R2 公开域名配置")
            }

            let manifest = try ManifestBuilder.make(
                bundleID: record.bundleID.isEmpty ? "com.wysign.app" : record.bundleID,
                version: version,
                title: record.title.isEmpty ? "无忧签" : record.title,
                ipaURL: ipaPublicURL
            )
            try await uploader.uploadData(
                manifest, key: manifestKey, contentType: "application/xml"
            )

            guard let manifestURL = config.publicURL(for: manifestKey),
                  let itmsURL = URL(string: ManifestBuilder.itmsURL(manifestURL: manifestURL.absoluteString)) else {
                throw R2Uploader.UploadError(message: "安装清单地址生成失败")
            }

            progress = 1
            statusText = "正在唤起系统安装…"
            let opened = await UIApplication.shared.open(itmsURL)
            busy = false
            statusText = ""
            if !opened {
                errorMessage = "系统未能打开安装链接（itms-services），可改用分享导出。"
                return false
            }
            return true
        } catch {
            busy = false
            progress = 0
            statusText = ""
            errorMessage = "公网安装失败：\(error.localizedDescription)"
            return false
        }
    }

    func deleteSigned(_ record: SignedRecord) {
        signedStore.delete(record)
        reload()
    }

    // MARK: 外部文件接收（微信“用其他应用打开”、AirDrop、文件 App 拖入）

    func handleOpenURL(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let dest = try InboxStore.copyIntoInbox(url)
                await MainActor.run { self.routeIncomingFile(dest) }
            } catch {
                await MainActor.run {
                    self.errorMessage = "接收文件失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func routeIncomingFile(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "ipa":
            pickedIPA = url
            selectedTab = 0
        case "p12", "pfx":
            importPrefillP12 = url
            openCertImport = true
            selectedTab = 2
        case "mobileprovision":
            importPrefillProfile = url
            openCertImport = true
            selectedTab = 2
        default:
            errorMessage = "暂不支持的文件类型：\(url.lastPathComponent)"
        }
    }

    // MARK: - 统一导入归类 / 成品导出 / 缓存清理

    /// 设置页、资源页手动选文件后的归类（DocumentPicker 已把文件复制进 Inbox）。
    func classifyImportedFile(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "ipa":
            pickedIPA = url
            selectedTab = 0
        case "p12", "pfx":
            importPrefillP12 = url
            openCertImport = true
            selectedTab = 2
        case "mobileprovision":
            importPrefillProfile = url
            openCertImport = true
            selectedTab = 2
        default:
            errorMessage = "不支持的文件类型：\(url.lastPathComponent)（仅支持 ipa / p12 / mobileprovision）"
        }
    }

    func signedIPAURL(_ record: SignedRecord) -> URL {
        signedStore.ipaURL(for: record)
    }

    /// 可安全清理的临时文件大小：签名 work 目录 + 本 App 产生的 input-/import- 临时项。
    func cacheSize() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0

        if let en = fm.enumerator(at: AppPaths.work, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let u as URL in en {
                total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }

        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for u in items where u.lastPathComponent.hasPrefix("import-") || u.lastPathComponent.hasPrefix("input-") {
                if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    if let en = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) {
                        for case let f as URL in en {
                            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                        }
                    }
                } else {
                    total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        }
        return total
    }

    func clearCaches() {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: AppPaths.work, includingPropertiesForKeys: nil) {
            for u in items { try? fm.removeItem(at: u) }
        }
        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for u in items where u.lastPathComponent.hasPrefix("import-") || u.lastPathComponent.hasPrefix("input-") {
                try? fm.removeItem(at: u)
            }
        }
    }
}
