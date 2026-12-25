import Foundation

/// 证书持久化：Documents/Certs/<uuid>/
///  - cert.p12 / profile.mobileprovision
///  - meta.json（CertBundle 序列化）
final class CertStore {

    private let root: URL
    private let fm = FileManager.default

    init(root: URL) {
        self.root = root
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func directory(for cert: CertBundle) -> URL {
        cert.directory(in: root)
    }

    func loadAll() -> [CertBundle] {
        guard let dirs = try? fm.contentsOfDirectory(at: root,
                                                    includingPropertiesForKeys: nil) else { return [] }
        var out: [CertBundle] = []
        for d in dirs where d.hasDirectoryPath {
            let meta = d.appendingPathComponent("meta.json")
            guard let data = try? Data(contentsOf: meta),
                  let b = try? JSONDecoder().decode(CertBundle.self, from: data) else { continue }
            out.append(b)
        }
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    /// 保存（包括 p12 / profile 二进制）
    @discardableResult
    func save(_ bundle: CertBundle) throws -> CertBundle {
        var b = bundle
        let dir = b.directory(in: root)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // 二进制落盘
        if let p12 = b._p12Data {
            try p12.write(to: dir.appendingPathComponent(b.p12FileName), options: [.atomic, .completeFileProtection])
            b._p12Data = nil
        }
        if let prof = b._profileData {
            try prof.write(to: dir.appendingPathComponent(b.profileFileName), options: [.atomic, .completeFileProtection])
            b._profileData = nil
        }

        let meta = try JSONEncoder().encode(b)
        try meta.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        return b
    }

    func delete(_ bundle: CertBundle) {
        try? fm.removeItem(at: bundle.directory(in: root))
    }
}
