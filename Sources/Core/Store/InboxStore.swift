import Foundation

/// App 内收件箱（Documents/Inbox）。
/// 文件放进这里后就永久属于 App 沙盒，不再受安全作用域过期或外部 URL 权限影响。
/// 同时开启 UIFileSharingEnabled 后，在“文件”App → 我的 iPhone → 无忧签 → Inbox 也能直接看到/放入文件。
enum InboxStore {

    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Inbox", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 把外部选中的文件复制进 Inbox，返回沙盒内永久路径。
    static func copyIntoInbox(_ src: URL) throws -> URL {
        let fm = FileManager.default
        let destDir = directory
        let standardSrc = src.standardizedFileURL.path
        if standardSrc.hasPrefix(destDir.standardizedFileURL.path + "/") {
            return src
        }

        let name = sanitizeFilename(src.lastPathComponent)
        let dest = destDir.appendingPathComponent(name, isDirectory: false)

        // 同名文件直接覆盖，避免重复堆积“xxx 2.ipa”
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        do {
            try fm.copyItem(at: src, to: dest)
        } catch {
            // copyItem 失败时退化为字节流读取写入（兼容部分安全作用域源）
            let data = try Data(contentsOf: src, options: [.mappedIfSafe])
            try data.write(to: dest, options: .atomic)
        }
        return dest
    }

    static func list(exts: [String]) -> [URL] {
        let fm = FileManager.default
        let dir = directory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let wanted = Set(exts.map { $0.lowercased() })
        return urls.filter { wanted.contains($0.pathExtension.lowercased()) }.sorted { a, b in
            let va = try? a.resourceValues(forKeys: [.contentModificationDateKey])
            let vb = try? b.resourceValues(forKeys: [.contentModificationDateKey])
            let da: Date = va?.contentModificationDate ?? Date.distantPast
            let db: Date = vb?.contentModificationDate ?? Date.distantPast
            return da > db
        }
    }

    static func fileSizeText(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values?.fileSize else { return "" }
        if size >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(size) / 1024.0 / 1024.0)
        }
        return String(format: "%.0f KB", Double(size) / 1024.0)
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
        return cleaned.isEmpty ? "file" : cleaned
    }
}
