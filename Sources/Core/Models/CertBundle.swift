import Foundation

/// 证书类型
enum CertKind: String, Codable, CaseIterable {
    case imported        // 用户导入 p12 + 描述文件（企业签 / 个人签 / 共享证书）
    case appleIDFree     // 免费 Apple ID，7 天
    case appleIDPaid     // 付费开发者账号，1 年

    var displayName: String {
        switch self {
        case .imported: return "导入证书"
        case .appleIDFree: return "Apple ID 自签（免费）"
        case .appleIDPaid: return "Apple ID 自签（付费）"
        }
    }

    var shortTag: String {
        switch self {
        case .imported: return "证书"
        case .appleIDFree: return "免费签"
        case .appleIDPaid: return "付费签"
        }
    }

    /// 是否需要联网获取证书
    var requiresNetwork: Bool { self != .imported }
}

/// 统一的证书产物。签名引擎只认这个结构，不关心证书从哪来。
struct CertBundle: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var kind: CertKind = .imported
    var alias: String = ""                 // 用户起的名字，如"公司企业证书"
    var createdAt: Date = Date()

    // 身份
    var teamID: String = ""
    var teamName: String = ""
    var bundleIDPrefix: String = ""        // 来自 application-identifier 前缀

    // 有效期
    var expireAt: Date?
    var creationDate: Date?

    // 文件（存 Documents/Certs/<id>/ 下）
    var p12FileName: String = ""
    var p12Password: String = ""
    var profileFileName: String = ""

    /// 描述文件里的设备白名单。nil 表示不限制（企业 in-house）。
    /// 这个字段决定签名前要不要做 UDID 拦截。
    var provisionedDevices: [String]?

    /// entitlements 以 plist 原始数据保存，避免 [String: Any] 无法 Codable
    var entitlementsData: Data = Data()

    /// Apple ID 通道在内存里生成的产物；落盘后由 CertStore 清空
    var _p12Data: Data?
    var _profileData: Data?

    var entitlements: [String: Any] {
        get {
            (try? PropertyListSerialization.propertyList(
                from: entitlementsData, options: [], format: nil
            )) as? [String: Any] ?? [:]
        }
        set {
            entitlementsData = (try? PropertyListSerialization.data(
                fromPropertyList: newValue, format: .binary, options: 0
            )) ?? Data()
        }
    }

    // MARK: - 计算属性

    var isInHouse: Bool { provisionedDevices == nil }

    var remainingDays: Int {
        guard let e = expireAt else { return 0 }
        return max(0, Calendar.current.dateComponents([.day], from: Date(), to: e).day ?? 0)
    }

    var isExpired: Bool {
        guard let e = expireAt else { return false }
        return e < Date()
    }

    var expireText: String {
        guard let e = expireAt else { return "未知" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: e)
    }

    /// 本机 UDID 是否被此描述文件允许
    func allows(udid: String) -> Bool {
        guard let devices = provisionedDevices else { return true }  // in-house 不限制
        let normalized = udid.replacingOccurrences(of: "-", with: "").uppercased()
        return devices.contains { $0.replacingOccurrences(of: "-", with: "").uppercased() == normalized }
    }

    // MARK: - 文件路径

    func directory(in base: URL) -> URL {
        base.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func p12URL(in base: URL) -> URL {
        directory(in: base).appendingPathComponent(p12FileName)
    }

    func profileURL(in base: URL) -> URL {
        directory(in: base).appendingPathComponent(profileFileName)
    }

    static func == (lhs: CertBundle, rhs: CertBundle) -> Bool { lhs.id == rhs.id }
}

/// UDID 格式校验（签名只认真 UDID，不接受 identifierForVendor）
enum UDIDValidator {
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
    }

    static func isValid(_ raw: String) -> Bool {
        let s = normalize(raw)
        // 旧机型 40 位 hex；新机型 24 位 + 校验位，长度 25 附近
        guard s.count == 40 || s.count == 24 || s.count == 25 else { return false }
        return s.allSatisfy { $0.isHexDigit }
    }

    /// 带连字符的展示格式（8-16）
    static func formatted(_ raw: String) -> String {
        let s = normalize(raw)
        guard s.count == 40 else { return s }
        let a = String(s.prefix(8))
        let b = String(s.dropFirst(8).prefix(16))
        let c = String(s.dropFirst(24))
        return "\(a)-\(b)\(c.isEmpty ? "" : "-\(c)")"
    }
}
