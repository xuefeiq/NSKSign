import Foundation

/// 统一管理 App 的可写存储子目录。
///
/// 关键教训（之前踩过的坑）：
/// 不能只探测 Documents 根目录能否写文件——根目录能写不代表 Documents/Inbox
/// 子文件夹能创建。这里对每个候选的“目标子目录本身”做：
/// createDirectory + 往目录内部写/删探测文件，全部通过才采用，逐级回退。
enum AppPaths {

    enum RootKind: String {
        case documents = "Documents"
        case appSupport = "AppSupport"
        case caches = "Caches"
        case tmp = "tmp"
    }

    private static let stateLock = NSLock()
    private static var resolvedCache: [String: (url: URL, label: String)] = [:]

    private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static var appSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WYSign", isDirectory: true)
    }

    private static var cachesBase: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WYSign", isDirectory: true)
    }

    private static var tmpBase: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WYSign", isDirectory: true)
    }

    private static func candidates(for name: String) -> [(label: String, url: URL)] {
        [
            ("Documents/\(name)", documentsURL.appendingPathComponent(name, isDirectory: true)),
            ("AppSupport/WYSign/\(name)", appSupportBase.appendingPathComponent(name, isDirectory: true)),
            ("Caches/WYSign/\(name)", cachesBase.appendingPathComponent(name, isDirectory: true)),
            ("tmp/WYSign/\(name)", tmpBase.appendingPathComponent(name, isDirectory: true))
        ]
    }

    /// 真正创建目录并往目录内部写探测文件，验证这个目录确实可用。
    static func verifyDirectoryUsable(_ dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: NSCocoaErrorDomain, code: 514, userInfo: [
                NSLocalizedDescriptionKey: "目标路径存在但不是文件夹"
            ])
        }

        let probe = dir.appendingPathComponent(".wysign-probe-\(UUID().uuidString)")
        try Data([1, 2, 3]).write(to: probe, options: .atomic)
        try? fm.removeItem(at: probe)
    }

    private static func resolve(name: String) -> (url: URL, label: String) {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let cached = resolvedCache[name] {
            return cached
        }

        for item in candidates(for: name) {
            do {
                try verifyDirectoryUsable(item.url)
                resolvedCache[name] = item
                return item
            } catch {
                continue
            }
        }

        let last = candidates(for: name).last!
        resolvedCache[name] = last
        return last
    }

    static var root: URL { inbox.deletingLastPathComponent() }
    static var rootKind: RootKind {
        let label = resolve(name: "Inbox").label
        if label.hasPrefix("Documents") { return .documents }
        if label.hasPrefix("AppSupport") { return .appSupport }
        if label.hasPrefix("Caches") { return .caches }
        return .tmp
    }

    static func dir(_ name: String) -> URL { resolve(name: name).url }

    static var inbox: URL { dir("Inbox") }
    static var certs: URL { dir("Certs") }
    static var signed: URL { dir("Signed") }
    static var work: URL { dir("WYSignWork") }

    static var activeInboxLabel: String { resolve(name: "Inbox").label }

    /// 输出每个候选“Inbox 目录本身”的真实探测结果与失败原因。
    static func diagnostics() -> String {
        var lines: [String] = []
        for item in candidates(for: "Inbox") {
            do {
                try verifyDirectoryUsable(item.url)
                lines.append("\(item.label): OK")
            } catch {
                let ns = error as NSError
                lines.append("\(item.label): FAIL \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            }
        }
        let active = resolve(name: "Inbox")
        lines.append("active=\(active.label) path=\(active.url.path)")
        return lines.joined(separator: "\n")
    }
}
