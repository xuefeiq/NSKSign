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

    /// 把 IPA 解包到目录，返回 .app 路径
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

    /// 把解包根目录（含 Payload）重新打包成 IPA
    ///
    /// 注意：**只收 Payload/ 下的文件**。解包根目录里通常还放着
    /// entitlements.plist、README 等中间产物，绝不能打进包里，
    /// 也绝不能把正在写出的 ipa 自己打进去。
    static func pack(folder: URL, to ipa: URL) throws {
        let fm = FileManager.default
        let writer = ZipWriter()

        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            throw ZipError.badArchive("无法遍历 \(folder.path)")
        }

        let rootPath = folder.standardizedFileURL.path
        let ipaPath = ipa.standardizedFileURL.path
        var files: [(String, URL)] = []

        for case let url as URL in enumerator {
            let rv = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if rv.isDirectory == true { continue }
            if rv.isSymbolicLink == true { continue }

            let abs = url.standardizedFileURL.path
            if abs == ipaPath { continue }

            var rel = abs
            if rel.hasPrefix(rootPath) {
                rel = String(rel.dropFirst(rootPath.count))
            }
            if rel.hasPrefix("/") { rel = String(rel.dropFirst()) }

            // 只收 Payload
            guard rel.hasPrefix("Payload/") else { continue }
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

        if fm.fileExists(atPath: ipa.path) {
            try fm.removeItem(at: ipa)
        }
        try writer.write(to: ipa)
    }

    /// 清理签名遗留（重签前必须删）
    static func cleanSignature(in appDir: URL) throws {
        let fm = FileManager.default
        let targets: Set<String> = ["_CodeSignature", "SC_Info", "CodeResources"]
        guard let enumerator = fm.enumerator(at: appDir, includingPropertiesForKeys: nil) else { return }
        var toRemove: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if targets.contains(name) {
                toRemove.append(url)
            } else if url.pathExtension == "app" && url.standardizedFileURL != appDir.standardizedFileURL {
                // 嵌套 app / extension：各自带 _CodeSignature
                let nested = url.appendingPathComponent("_CodeSignature")
                if fm.fileExists(atPath: nested.path) { toRemove.append(nested) }
            } else if url.pathExtension == "framework" {
                let nested = url.appendingPathComponent("_CodeSignature")
                if fm.fileExists(atPath: nested.path) { toRemove.append(nested) }
            }
        }
        for u in toRemove {
            try? fm.removeItem(at: u)
        }
    }

    /// 把描述文件铺进所有嵌套 bundle（.appex / .xpc / 嵌套 .app）
    ///
    /// zsign 的单证书路径只给主 App 写 embedded.mobileprovision，嵌套 appex 不写；
    /// 而全能签成功包里 appex 是带 embedded.mobileprovision 的，缺了它 iOS 校验
    /// 嵌套代码签名会直接失败（第三轮对照查出的 6 个 bug 之一）。
    static func installProvision(profile: URL, in appDir: URL) throws {
        let fm = FileManager.default
        let provData = try Data(contentsOf: profile)
        let mainPath = appDir.standardizedFileURL.path
        guard let en = fm.enumerator(at: appDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var nested: [URL] = []
        for case let url as URL in en {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let ext = url.pathExtension
            if ext == "appex" || ext == "xpc" || (ext == "app" && url.standardizedFileURL.path != mainPath) {
                nested.append(url)
            }
        }
        for bundle in nested {
            let dst = bundle.appendingPathComponent("embedded.mobileprovision")
            try provData.write(to: dst, options: .atomic)
        }
    }

    /// 把真正的 Mach-O 可执行文件设为 0755（zip 重打包后权限常丢）
    static func fixExecutablePermissions(in appDir: URL, executableName: String) throws {
        let fm = FileManager.default
        let main = appDir.appendingPathComponent(executableName)
        if fm.fileExists(atPath: main.path) {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: main.path)
        }
        if let en = fm.enumerator(at: appDir, includingPropertiesForKeys: nil) {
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
