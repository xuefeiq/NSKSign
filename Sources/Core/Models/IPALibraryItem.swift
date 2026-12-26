import Foundation

/// 「资源」页里的一个 IPA。只读取 zip 中的 Info.plist，不整包解压。
struct IPALibraryItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let fileName: String
    let fileSize: Int64
    let modified: Date

    let displayName: String
    let version: String
    let bundleID: String

    init(url: URL) {
        self.url = url
        self.fileName = url.lastPathComponent
        let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        self.fileSize = Int64(rv?.fileSize ?? 0)
        self.modified = rv?.contentModificationDate ?? .distantPast

        var fallbackName = url.deletingPathExtension().lastPathComponent
        var ver = ""
        var bid = ""

        if let info = try? IPAArchive.appInfo(of: url) {
            if let dn = (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String), !dn.isEmpty {
                fallbackName = dn
            }
            ver = (info["CFBundleShortVersionString"] as? String) ?? ""
            bid = (info["CFBundleIdentifier"] as? String) ?? ""
        }

        self.displayName = fallbackName
        self.version = ver
        self.bundleID = bid
        self.id = url.path
    }

    var sizeText: String { InboxStore.fileSizeText(url) }

    var initial: String {
        String(displayName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    /// 图标底色：按名字稳定选一个系统色
    var tintIndex: Int {
        abs(displayName.hashValue) % Self.palette.count
    }

    static let palette: [String] = ["#3B82F6", "#10B981", "#F59E0B", "#8B5CF6",
                                    "#EF4444", "#06B6D4", "#EC4899", "#6366F1"]

    static func == (lhs: IPALibraryItem, rhs: IPALibraryItem) -> Bool { lhs.url == rhs.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}
