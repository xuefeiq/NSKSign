import Foundation

/// 统一管理 App 的可写存储根。
///
/// 正常情况下使用 Documents（可在“文件”App 中查看 Inbox）。
/// 当 Documents 因沙盒/容器/文件提供程序异常而不可写时（例如
/// “You don't have permission to save the file Inbox in Documents”），
/// 自动回退到 Caches，再回退到 tmp，保证“导入 → 签名 → 安装”主链路可用。
enum AppPaths {

    enum RootKind: String {
        case documents = "Documents"
        case caches = "Caches"
        case tmp = "tmp"
    }

    private static let stateLock = NSLock()
    private static var cachedRoot: URL?
    private static var cachedKind: RootKind?

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var cachesURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    static var tmpURL: URL {
        FileManager.default.temporaryDirectory
    }

    /// 选择第一个“可创建目录且能成功写入探测文件”的根。结果缓存（一次启动内不变）。
    static func writableRoot() -> (url: URL, kind: RootKind) {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let r = cachedRoot, let k = cachedKind {
            return (r, k)
        }

        let candidates: [(URL, RootKind)] = [
            (documentsURL, .documents),
            (cachesURL, .caches),
            (tmpURL, .tmp)
        ]

        for (url, kind) in candidates {
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true
                )
                let probe = url.appendingPathComponent(
                    ".wysign-write-probe-\(UUID().uuidString)"
                )
                try Data([1]).write(to: probe, options: .atomic)
                try? FileManager.default.removeItem(at: probe)

                cachedRoot = url
                cachedKind = kind
                return (url, kind)
            } catch {
                // 该根不可写，尝试下一个。
                continue
            }
        }

        // 理论上 tmp 永远可写；最后兜底返回 tmp。
        let fallback = tmpURL
        cachedRoot = fallback
        cachedKind = .tmp
        return (fallback, .tmp)
    }

    static var root: URL { writableRoot().url }
    static var rootKind: RootKind { writableRoot().kind }

    /// 在当前可写根下创建/获取一个子目录。
    static func dir(_ name: String) -> URL {
        let d = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true
        )
        return d
    }

    static var inbox: URL { dir("Inbox") }
    static var certs: URL { dir("Certs") }
    static var signed: URL { dir("Signed") }
    static var work: URL { dir("WYSignWork") }

    /// 生成三个候选目录的存在性/可写性诊断文本，用于错误弹窗。
    static func diagnostics() -> String {
        let fm = FileManager.default
        var lines: [String] = []

        let items: [(String, URL)] = [
            ("Documents", documentsURL),
            ("Caches", cachesURL),
            ("tmp", tmpURL)
        ]

        for (label, url) in items {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            var writable = false
            var writeErr = ""

            if exists {
                let probe = url.appendingPathComponent(
                    ".wysign-probe-\(UUID().uuidString)"
                )
                do {
                    try Data([1]).write(to: probe, options: .atomic)
                    writable = true
                    try? fm.removeItem(at: probe)
                } catch {
                    writeErr = (error as NSError).localizedDescription
                }
            }

            var line = "\(label): exists=\(exists) isDir=\(isDir.boolValue) writable=\(writable)"
            if !writeErr.isEmpty { line += " err=\(writeErr)" }
            line += "\n  path=\(url.path)"
            lines.append(line)
        }

        lines.append("activeRoot=\(rootKind.rawValue)")
        return lines.joined(separator: "\n")
    }
}
