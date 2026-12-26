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

    /// 确保 Inbox 目录存在，创建失败时抛出明确错误。
    static func ensureDirectory() throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Inbox", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 把外部选中的文件复制进 Inbox，返回沙盒内永久路径。
    ///
    /// 针对“从文件 App / 微信 / iCloud 选文件”的兼容处理：
    /// 1. 先 startAccessingSecurityScopedResource 拿到安全作用域权限；
    /// 2. 用 NSFileCoordinator 协调读取，文件提供程序 / iCloud 按需下载时会等待物化；
    /// 3. 分块流式拷贝，避免大 IPA 一次性读入内存；
    /// 4. copyItem、Data 读取、流式拷贝逐级兜底；
    /// 5. 仍失败时抛出带诊断信息的中文错误。
    static func copyIntoInbox(_ src: URL) throws -> URL {
        let fm = FileManager.default
        let destDir = try ensureDirectory()

        // 已经在 Inbox 里（例如微信“用其他应用打开”时系统已复制到这里），直接返回。
        let standardizedSrc = src.standardizedFileURL
        let standardizedDir = destDir.standardizedFileURL
        if standardizedSrc.path.hasPrefix(standardizedDir.path + "/") {
            return src
        }

        // 选到的是文件夹而不是文件：给出可操作的提示。
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue {
            throw InboxImportError.pickedFolder(name: src.lastPathComponent)
        }

        let name = sanitizeFilename(src.lastPathComponent)
        let dest = destDir.appendingPathComponent(name, isDirectory: false)

        // 同名文件直接覆盖，避免重复堆积“xxx 2.ipa”。
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }

        let accessed = src.startAccessingSecurityScopedResource()
        defer { if accessed { src.stopAccessingSecurityScopedResource() } }

        var technicalError: Error?

        // 方案 1：NSFileCoordinator 协调读取（会等待 iCloud / 文件提供程序下载）。
        var coordError: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: src, options: [.withoutChanges], error: &coordError) { coordinatedURL in
            do {
                // 触发 iCloud 下载（非 iCloud 文件会直接忽略错误）。
                try? fm.startDownloadingUbiquitousItem(at: coordinatedURL)
                try streamCopy(from: coordinatedURL, to: dest)
            } catch {
                technicalError = error
            }
        }
        if let coordError { technicalError = coordError }

        // 方案 2：普通 copyItem。
        if !fm.fileExists(atPath: dest.path) {
            do {
                try fm.copyItem(at: src, to: dest)
            } catch {
                technicalError = error
            }
        }

        // 方案 3：分块流式读取（安全作用域 / 部分文件提供程序下比 copyItem 更稳）。
        if !fm.fileExists(atPath: dest.path) {
            do {
                try streamCopy(from: src, to: dest)
            } catch {
                technicalError = error
            }
        }

        // 结果校验：必须存在且非 0 字节。
        guard fm.fileExists(atPath: dest.path) else {
            throw InboxImportError.unreachable(src: src, underlying: technicalError)
        }
        let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size <= 0 {
            try? fm.removeItem(at: dest)
            throw InboxImportError.emptyFile(name: name)
        }

        return dest
    }

    /// 分块流式拷贝，1MB 一块，避免大文件一次性进内存。
    private static func streamCopy(from src: URL, to dest: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        fm.createFile(atPath: dest.path, contents: nil, attributes: nil)

        let input = try FileHandle(forReadingFrom: src)
        let output = try FileHandle(forWritingTo: dest)
        defer {
            try? input.close()
            try? output.close()
        }

        let chunkSize = 1024 * 1024
        while true {
            let data = try input.read(upToCount: chunkSize)
            guard let data, !data.isEmpty else { break }
            try output.write(contentsOf: data)
        }
        try output.synchronize()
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

/// 导入失败的中文错误，附带可操作建议与底层诊断。
enum InboxImportError: LocalizedError {
    case pickedFolder(name: String)
    case emptyFile(name: String)
    case unreachable(src: URL, underlying: Error?)

    var errorDescription: String? {
        switch self {
        case .pickedFolder(let name):
            return "你选到的是一个文件夹（\(name)）。请进入该文件夹，选择里面的 .ipa / .p12 / .mobileprovision 文件。"

        case .emptyFile(let name):
            return "文件 \(name) 复制后大小为 0，可能还没下载完成或已损坏。请在「文件」App 里点开等它下载完，再重新选择。"

        case .unreachable(let src, let underlying):
            var msg = "无法读取所选文件（\(src.lastPathComponent)）。"
            msg += "它可能还在 iCloud / 微信云端没有下载到本机，或已被移动、删除。"
            msg += "请先在「文件」App（或微信聊天里）点开该文件，等它下载完成后再选；"
            msg += "也可以直接在微信里点文件 → 右上角「…」→「用其他应用打开」→ 选无忧签，或把文件放进「文件」App 的 我的 iPhone/无忧签/Inbox 后从列表点选。"
            if let underlying {
                let ns = underlying as NSError
                msg += "\n\n诊断：\(ns.domain) \(ns.code) \(ns.localizedDescription)"
            }
            return msg
        }
    }
}
