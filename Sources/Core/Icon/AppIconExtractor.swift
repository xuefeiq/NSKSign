import UIKit
import CryptoKit

/// 从 IPA 中提取主 App 图标并缓存为 PNG，供资源/已签名列表显示。
/// 只按需读取 zip 条目，不整包解压；提取失败返回 nil，由 UI 用首字母色块兜底。
enum AppIconExtractor {

    /// 已缓存且可解码的图标文件；没有则返回 nil。
    static func cachedIconURL(forIPA ipaURL: URL) -> URL? {
        let url = cacheFileURL(forIPA: ipaURL)
        guard FileManager.default.fileExists(atPath: url.path),
              let image = UIImage(contentsOfFile: url.path),
              image.size.width >= 8 else { return nil }
        return url
    }

    /// 提取图标并写入缓存（后台线程调用）。
    @discardableResult
    static func extractAndCache(forIPA ipaURL: URL) -> URL? {
        let out = cacheFileURL(forIPA: ipaURL)
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard let data = extractBestIconData(ipaURL: ipaURL) else { return nil }

        if let image = UIImage(data: data), let png = image.pngData() {
            try? png.write(to: out, options: .atomic)
        } else {
            // 经 App Store 优化（pngcrush）的图标可能无法重新编码，
            // 直接落原始数据，UIImage(contentsOfFile:) 仍可正常显示。
            try? data.write(to: out, options: .atomic)
        }
        guard FileManager.default.fileExists(atPath: out.path) else { return nil }
        return out
    }

    static func cacheFileURL(forIPA ipaURL: URL) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("WYIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(ipaURL.path.utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(key).png")
    }

    // MARK: - 选择最合适的图标数据

    private static func extractBestIconData(ipaURL: URL) -> Data? {
        guard let reader = try? ZipReader(url: ipaURL) else { return nil }
        guard let infoEntry = reader.entries.first(where: {
            $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist")
        }) else { return nil }

        // zip 内是相对路径（Payload/X.app/...），不能用 URL 补成绝对路径再做前缀匹配。
        let components = infoEntry.name.split(separator: "/", omittingEmptySubsequences: false)
        let appPrefix = components.dropLast().joined(separator: "/") + "/"
        let appDirName = components.dropLast().last.map(String.init) ?? "App.app"

        var info: [String: Any] = [:]
        if let data = try? reader.read(infoEntry),
           let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let dict = obj as? [String: Any] {
            info = dict
        }

        let bases = iconBaseNames(info: info)
        let pngEntries = reader.entries.filter {
            $0.name.hasPrefix(appPrefix) && !$0.isDirectory &&
            $0.name.lowercased().hasSuffix(".png")
        }

        func score(_ entry: ZipEntry) -> Int {
            let name = entry.name.lowercased()
            var value = 0
            if name.contains("@3x") { value += 300 }
            else if name.contains("@2x") { value += 200 }
            if name.contains("~ipad") { value += 20 }
            value += Int(min(entry.uncompressedSize, UInt32(5_000_000)) / 1024)
            return value
        }

        func iconStem(_ entryName: String) -> String {
            let fileName = entryName.split(separator: "/").last.map(String.init) ?? entryName
            var stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            if let range = stem.range(of: "@", options: .backwards) {
                stem = String(stem[..<range.lowerBound])
            }
            if let range = stem.range(of: "~") {
                stem = String(stem[..<range.lowerBound])
            }
            return stem.lowercased()
        }

        func matchesDeclared(_ entryName: String) -> Bool {
            let stem = iconStem(entryName)
            return bases.contains { base in
                let b = base.lowercased()
                return stem == b || stem.hasPrefix(b) || b.hasPrefix(stem)
            }
        }

        // 1) Info.plist 的 CFBundleIcons 明确声明的图标文件
        let declared = pngEntries
            .filter { matchesDeclared($0.name) }
            .sorted { score($0) > score($1) }
        for entry in declared {
            if let data = try? reader.read(entry), UIImage(data: data) != nil {
                return data
            }
        }

        // 2) 文件名符合 AppIcon / Icon 约定的散图（排除启动图）
        let keyword = pngEntries.filter { entry in
            let name = entry.name.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
            if name.contains("launch") || name.contains("default") || name.contains("storyboard") {
                return false
            }
            return name.contains("appicon") || name.hasPrefix("icon") || name.contains("-icon")
        }.sorted { score($0) > score($1) }
        for entry in keyword {
            if let data = try? reader.read(entry), UIImage(data: data) != nil {
                return data
            }
        }

        // 3) 图标被编译进 Assets.car：仅解出 car + Info.plist，尝试用系统 bundle 读取
        if let carEntry = reader.entries.first(where: {
            $0.name.hasPrefix(appPrefix) && $0.name.hasSuffix("/Assets.car")
        }) {
            var names = bases
            if let primary = primaryIconName(info: info) { names.insert(primary, at: 0) }
            names.append("AppIcon")
            if let image = loadImageFromCar(
                reader: reader,
                carEntry: carEntry,
                infoData: try? reader.read(infoEntry),
                appDirName: appDirName,
                names: names
            ), let png = image.pngData() {
                return png
            }
        }

        return nil
    }

    private static func iconBaseNames(info: [String: Any]) -> [String] {
        var result: [String] = []

        func collect(icons: [String: Any]) {
            if let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] {
                if let files = primary["CFBundleIconFiles"] as? [String] {
                    result.append(contentsOf: files)
                }
                if let name = primary["CFBundleIconName"] as? String {
                    result.append(name)
                }
            }
            if let files = icons["CFBundleIconFiles"] as? [String] {
                result.append(contentsOf: files)
            }
        }

        if let iphone = info["CFBundleIcons"] as? [String: Any] {
            collect(icons: iphone)
        }
        if let ipad = info["CFBundleIcons~ipad"] as? [String: Any] {
            collect(icons: ipad)
        }
        if let oldFiles = info["CFBundleIconFiles"] as? [String] {
            result.append(contentsOf: oldFiles)
        }

        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    private static func primaryIconName(info: [String: Any]) -> String? {
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = info[key] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let name = primary["CFBundleIconName"] as? String,
               !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private static func loadImageFromCar(reader: ZipReader,
                                         carEntry: ZipEntry,
                                         infoData: Data?,
                                         appDirName: String,
                                         names: [String]) -> UIImage? {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("wyicon-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let appDir = tmp
            .appendingPathComponent("Payload", isDirectory: true)
            .appendingPathComponent(appDirName, isDirectory: true)

        do {
            try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
            try reader.read(carEntry).write(to: appDir.appendingPathComponent("Assets.car"))
            if let infoData {
                try infoData.write(to: appDir.appendingPathComponent("Info.plist"))
            }
        } catch {
            return nil
        }

        let bundle = Bundle(url: appDir)
        for name in names {
            if let image = UIImage(named: name, in: bundle, compatibleWith: nil),
               image.size.width >= 8 {
                return image
            }
        }
        return nil
    }
}
