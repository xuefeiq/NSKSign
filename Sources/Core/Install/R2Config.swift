import Foundation
import Combine
import Security

/// Cloudflare R2 公网分发配置。
/// Account ID / 桶名 / 公开域名 / Access Key ID 存 UserDefaults；
/// Secret Access Key 只存钥匙串。公开标识本就会出现在下载 URL 中，可预填默认桶。
final class R2ConfigStore: ObservableObject {
    static let shared = R2ConfigStore()

    @Published var accountID: String
    @Published var bucket: String
    @Published var publicBase: String
    @Published var accessKeyID: String
    @Published var secretAccessKey: String

    private let defaults = UserDefaults.standard
    private let keychainService = "com.wysign.app.r2"
    private let secretAccount = "secretAccessKey"

    static let defaultAccountID = "deec45c186cf56341b6458b4795f9427"
    static let defaultBucket = "wysign-ota"
    static let defaultPublicBase = "https://pub-db011899656b4cef8e01d2770b2b0fd1.r2.dev"

    private enum K {
        static let account = "wysign.r2.accountID"
        static let bucket = "wysign.r2.bucket"
        static let base = "wysign.r2.publicBase"
        static let ak = "wysign.r2.accessKeyID"
    }

    init() {
        let d = UserDefaults.standard
        accountID = d.string(forKey: K.account) ?? Self.defaultAccountID
        bucket = d.string(forKey: K.bucket) ?? Self.defaultBucket
        publicBase = d.string(forKey: K.base) ?? Self.defaultPublicBase
        accessKeyID = d.string(forKey: K.ak) ?? ""
        secretAccessKey = KeychainHelper.get(service: keychainService, account: secretAccount) ?? ""
    }

    /// 保存表单。secret 输入框留空表示不修改已存密钥。
    func save(accountID acc: String, bucket bkt: String, publicBase base: String,
              accessKeyID ak: String, secretAccessKey sk: String) {
        let acc = acc.trimmingCharacters(in: .whitespacesAndNewlines)
        let bkt = bkt.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let ak = ak.trimmingCharacters(in: .whitespacesAndNewlines)
        let sk = sk.trimmingCharacters(in: .whitespacesAndNewlines)

        accountID = acc
        bucket = bkt
        publicBase = base
        accessKeyID = ak
        defaults.set(acc, forKey: K.account)
        defaults.set(bkt, forKey: K.bucket)
        defaults.set(base, forKey: K.base)
        defaults.set(ak, forKey: K.ak)

        if !sk.isEmpty {
            KeychainHelper.set(sk, service: keychainService, account: secretAccount)
            secretAccessKey = sk
        } else {
            secretAccessKey = KeychainHelper.get(service: keychainService, account: secretAccount) ?? ""
        }
        objectWillChange.send()
    }

    var isConfigured: Bool {
        !accountID.isEmpty && !bucket.isEmpty && !normalizedPublicBase.isEmpty
            && !accessKeyID.isEmpty && !secretAccessKey.isEmpty
    }

    var normalizedPublicBase: String {
        var base = publicBase.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    /// 拼接桶内对象的公开访问 URL（按路径段编码）。
    func publicURL(for key: String) -> URL? {
        let encoded = key.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "\(normalizedPublicBase)/\(encoded)")
    }

    func makeUploader() -> R2Uploader? {
        guard isConfigured else { return nil }
        return R2Uploader(
            accountID: accountID,
            bucket: bucket,
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey
        )
    }
}

/// 最简钥匙串读写（GenericPassword）。
enum KeychainHelper {
    static func set(_ value: String, service: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func get(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
