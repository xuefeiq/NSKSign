import Foundation

/// App 内收件箱（Inbox）。
/// 目录由 AppPaths 对每个候选子目录做“建目录 + 内部写文件”实测后选定，
/// 若 Documents/Inbox 不可用会自动落到 Application Support / Caches / tmp。
enum InboxStore {

    static var directory: URL { AppPaths.inbox }

    static func copyIntoInbox(_ src: URL) throws -> URL {
        let fm = FileManager.default

        // 已经在当前 Inbox 目录里：直接返回。
        let standardizedSrc = src.standardizedFileURL
        let destDir = AppPaths.inbox
        if standardizedSrc.path.hasPrefix(destDir.standardizedFileURL.path + "/") {
            return src
        }

        let accessed = src.startAccessingSecurityScopedResource()
        defer { if accessed { src.stopAccessingSecurityScopedResource() } }

        // 1. 先明确区分：到底是“源文件不存在”，还是“目标写入失败”。
        var isDir: ObjCBool = false
        let srcExists = fm.fileExists(atPath: src.path, isDirectory: &isDir)
        if !srcExists {
            throw InboxImportError.sourceMissing(path: src.path, diagnostics: AppPaths.diagnostics())
        }
        if isDir.boolValue {
            throw InboxImportError.pickedFolder(name: src.lastPathComponent)
        }

        let name = sanitizeFilename(src.lastPathComponent)
        let dest = destDir.appendingPathComponent(name, isDirectory: false)
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }

        var errors: [String] = []

        // 2. 首选系统原生 copyItem（本地临时副本直接复制最快最稳）。
        do {
            try fm.copyItem(at: src, to: dest)
            if try validNonEmptyFile(dest) { return dest }
        } catch {
            errors.append("copyItem: \(Self.describeError(error))")
        }
        try? fm.removeItem(at: dest)

        // 3. 兜底：分块流式拷贝（先打开源句柄再建目标文件，失败不留 0 字节占位文件）。
        do {
            try streamCopy(from: src, to: dest)
            if try validNonEmptyFile(dest) { return dest }
        } catch {
            errors.append("stream: \(Self.describeError(error))")
        }
        try? fm.removeItem(at: dest)

        // 4. 最后兜底：NSFileCoordinator 协调读取后再流式拷贝（兼容部分文件提供程序）。
        do {
            var coordError: NSError?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: src, options: [], error: &coordError) { coordinatedURL in
                do {
                    try streamCopy(from: coordinatedURL, to: dest)
                } catch {
                    errors.append("coordStream inner: \(Self.describeError(error))")
                }
            }
            if let coordError {
                errors.append("coord: \(Self.describeError(coordError))")
            }
            if try validNonEmptyFile(dest) { return dest }
        }
        try? fm.removeItem(at: dest)

        throw InboxImportError.copyFailedToInbox(
            name: name,
            srcSize: fileSize(src),
            destDir: destDir,
            attempts: errors,
            diagnostics: AppPaths.diagnostics()
        )
    }

    private static func validNonEmptyFile(_ url: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 0
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private static func describeError(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
    }

    /// 分块流式拷贝：先打开输入句柄，确认能读再创建目标文件。
    private static func streamCopy(from src: URL, to dest: URL) throws {
        let fm = FileManager.default
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }

        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        guard fm.createFile(atPath: dest.path, contents: nil) else {
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
                NSLocalizedDescriptionKey: "无法创建目标文件：\(dest.path)"
            ])
        }

        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }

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

/// 导入失败的中文错误，明确区分“源文件问题”与“目标目录写入问题”。
enum InboxImportError: LocalizedError {
    case pickedFolder(name: String)
    case sourceMissing(path: String, diagnostics: String)
    case copyFailedToInbox(name: String, srcSize: Int, destDir: URL, attempts: [String], diagnostics: String)

    var errorDescription: String? {
        switch self {
        case .pickedFolder(let name):
            return "你选到的是一个文件夹（\(name)）。请进入该文件夹，选择里面的 .ipa / .p12 / .mobileprovision 文件。"

        case .sourceMissing(let path, let diagnostics):
            return "源文件在复制前就不存在（系统临时路径已失效）：\n\(path)\n\n存储目录探测：\n\(diagnostics)"

        case .copyFailedToInbox(let name, let srcSize, let destDir, let attempts, let diagnostics):
            var msg = "已读到源文件 \(name)（大小 \(srcSize) 字节），但写入 App 目录失败。\n"
            msg += "当前目标目录：\(destDir.path)\n\n"
            msg += "各写入尝试结果：\n" + attempts.joined(separator: "\n")
            msg += "\n\n存储目录探测：\n" + diagnostics
            return msg
        }
    }
}
