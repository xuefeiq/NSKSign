import Foundation
import SwiftUI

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

    /// 生成安装链接。注意顺序：必须先 start() 拿到真实端口，再拼 URL。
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
