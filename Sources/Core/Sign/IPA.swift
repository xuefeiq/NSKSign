import Foundation

/// IPA 包处理：解包 → 定位 .app → 改配置 → 重打包
enum IPAArchive {

    /// 只读 Info.plist 里的 Bundle ID（不改包）
    static func currentBundleID(of ipaURL: URL) throws -> String {
        let reader = try ZipReader(url: ipaURL)
        guard let entry = reader.entries.first(where: {
            $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist")
        }) else {
            throw ZipError.badArchive("没有找到 Payload/*.app/Info.plist")
        }
        let data = try reader.read(entry)
        guard let obj = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ), let dict = obj as? [String: Any],
              let bid = dict["CFBundleIdentifier"] as? String else {
            throw ZipError.badArchive("Info.plist 里没有 CFBundleIdentifier")
        }
        return bid
    }

    /// 只读 Info.plist（不整包解包）
    static func appInfo(of ipaURL: URL) throws -> [String: Any] {
        let reader = try ZipReader(url: ipaURL)
        guard let entry = reader.entries.first(where: {
            $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist")
        }) else {
            throw ZipError.badArchive("不是合法的 IPA")
        }
        let data = try reader.read(entry)
        guard let obj = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ), let dict = obj as? [String: Any] else {
            throw ZipError.badArchive("Info.plist 损坏")
        }
        return dict
    }

    /// 把 IPA 解包到目录（只解 Payload 以及 _CodeSignature 先删后重写类的东西）
    @discardableResult
    static func extract(ipa: URL, to dir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let reader = try ZipReader(url: ipa)
        for e in reader.entries where !e.isDirectory {
            // 防目录穿越
            guard !e.name.contains("..") && !e.name.hasPrefix("/") else { continue }
            let target = dir.appendingPathComponent(e.name)
            try fm.createDirectory(at: target.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            let data = try reader.read(e)
            try data.write(to: target, options: .atomic)
            if e.isExecutable {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            }
        }

        // 定位 .app
        let payload = dir.appendingPathComponent("Payload", isDirectory: true)
        let apps = (try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "app" } ?? []
        guard let app = apps.first else {
            throw ZipError.badArchive("Payload 下没有 .app")
        }
        return app
    }

    /// 把目录重新打包成 IPA
    static func pack(folder: URL, to ipa: URL) throws {
        let fm = FileManager.default
        let writer = ZipWriter()

        // 保持相对路径，Payload/ 开头
        let root = folder
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw ZipError.badArchive("无法遍历 \(root.path)")
        }

        let rootPath = root.standardizedFileURL.path
        var files: [(String, URL)] = []
        for case let url as URL in enumerator {
            let rv = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if rv.isDirectory == true { continue }
            if rv.isSymbolicLink == true { continue }
            var rel = url.standardizedFileURL.path
            if rel.hasPrefix(rootPath) {
                rel = String(rel.dropFirst(rootPath.count))
            }
            if rel.hasPrefix("/") { rel = String(rel.dropFirst()) }
            files.append((rel, url))
        }
        files.sort { $0.0 < $1.0 }

        for (rel, url) in files {
            let data = try Data(contentsOf: url)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let perm = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            let executable = (perm & 0o111) != 0
            try writer.addFile(path: rel, data: data, executable: executable)
        }

        try? fm.removeItem(at: ipa)
        try writer.write(to: ipa)
    }

    /// 清理签名遗留（重签前必须删）
    static func cleanSignature(in appDir: URL) throws {
        let fm = FileManager.default
        let targets = [
            "_CodeSignature",
            "SC_Info",
            "CodeResources",
        ]
        guard let enumerator = fm.enumerator(at: appDir, includingPropertiesForKeys: nil) else { return }
        var toRemove: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let parentIsApp = url.deletingLastPathComponent().pathExtension == "app"
            let parentIsFramework = url.deletingLastPathComponent().pathExtension == "framework"
            if targets.contains(name) {
                toRemove.append(url)
            } else if name.hasSuffix(".app") && url.standardizedFileURL != appDir.standardizedFileURL
                        && (parentIsApp || parentIsFramework || url.path.contains("/PlugIns/")) {
                // 嵌套 app / extension
                let nested = url.appendingPathComponent("_CodeSignature")
                if fm.fileExists(atPath: nested.path) { toRemove.append(nested) }
            }
        }
        for u in toRemove {
            try? fm.removeItem(at: u)
        }
    }

    /// 把真正的 Mach-O 可执行文件设为 0755（zip 重打包后权限常丢）
    static func fixExecutablePermissions(in appDir: URL, executableName: String) throws {
        let fm = FileManager.default
        let main = appDir.appendingPathComponent(executableName)
        if fm.fileExists(atPath: main.path) {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: main.path)
        }
        // Frameworks 里的同名二进制
        if let en = fm.enumerator(at: appDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in en {
                guard url.pathExtension == "framework" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                let bin = url.appendingPathComponent(name)
                if fm.fileExists(atPath: bin.path) {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
                }
            }
        }
    }
}
