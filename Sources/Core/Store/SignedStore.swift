import Foundation

/// 一条已签名记录
struct SignedRecord: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String = ""
    var bundleID: String = ""
    var version: String = ""
    var ipaFileName: String = ""
    var certAlias: String = ""
    var signedAt: Date = Date()

    var expireHint: String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
        return f.string(from: signedAt)
    }
}

/// 成品存放：Documents/Signed/
final class SignedStore: @unchecked Sendable {

    private let root: URL
    private let fm = FileManager.default
    private let metaName = "records.json"

    init(root: URL) {
        self.root = root
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private var metaURL: URL { root.appendingPathComponent(metaName) }

    func ipaURL(for record: SignedRecord) -> URL {
        root.appendingPathComponent(record.ipaFileName)
    }

    func loadAll() -> [SignedRecord] {
        guard let data = try? Data(contentsOf: metaURL),
              let list = try? JSONDecoder().decode([SignedRecord].self, from: data) else {
            return []
        }
        // 过滤掉文件已不存在的记录
        return list.filter { fm.fileExists(atPath: ipaURL(for: $0).path) }
            .sorted { $0.signedAt > $1.signedAt }
    }

    /// 把签好的 ipa 移进成品目录并登记
    @discardableResult
    func adopt(ipa sourceURL: URL, title: String, bundleID: String,
               version: String, certAlias: String) throws -> SignedRecord {
        var rec = SignedRecord()
        rec.title = title
        rec.bundleID = bundleID
        rec.version = version
        rec.certAlias = certAlias
        rec.ipaFileName = "\(rec.id.uuidString).ipa"
        let dest = ipaURL(for: rec)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: sourceURL, to: dest)

        var list = loadAll()
        list.append(rec)
        try persist(list)
        return rec
    }

    func delete(_ record: SignedRecord) {
        try? fm.removeItem(at: ipaURL(for: record))
        var list = loadAll()
        list.removeAll { $0.id == record.id }
        try? persist(list)
    }

    private func persist(_ list: [SignedRecord]) throws {
        let data = try JSONEncoder().encode(list)
        try data.write(to: metaURL, options: .atomic)
    }
}
