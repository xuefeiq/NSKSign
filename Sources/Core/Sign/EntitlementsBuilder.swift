import Foundation

/// 生成重签时注入的 entitlements。
///
/// 铁律：**只能从描述文件里取，不能凭空加**。多一个 key 系统就报「无法验证 App」。
/// 但有两个 key 必须跟着 Bundle ID 一起改，否则装上了也起不来：
///   - application-identifier
///   - keychain-access-groups
///
enum EntitlementsBuilder {

    /// 签名引擎明确不支持 / 必须剔除的 key
    static let strippedKeys: Set<String> = [
        "com.apple.developer.icloud-container-environment",
        "com.apple.developer.ubiquity-kvstore-identifier",
        "beta-reports-active",
    ]

    /// 决定最终写进包里的 Bundle ID
    ///
    /// 规则：
    /// 1. 用户显式指定 → 用它
    /// 2. 描述文件的 AppID 不是通配（不含 *）→ 必须用描述文件里的
    /// 3. 通配 → 保留 IPA 原本的 Bundle ID
    static func resolveBundleID(
        original: String,
        provisionEntitlements: [String: Any],
        userSpecified: String?
    ) -> String {
        if let u = userSpecified, !u.trimmingCharacters(in: .whitespaces).isEmpty {
            return u.trimmingCharacters(in: .whitespaces)
        }
        if let appID = provisionEntitlements["application-identifier"] as? String {
            let parts = appID.split(separator: ".", maxSplits: 1)
            if parts.count == 2 {
                let suffix = String(parts[1])
                if !suffix.contains("*") {
                    return suffix          // 绑定具体 AppID
                }
            }
        }
        return original
    }

    /// 构造最终 entitlements
    static func build(
        from provisionEntitlements: [String: Any],
        teamID: String,
        bundleID: String,
        kind: CertKind
    ) -> [String: Any] {
        var ents = provisionEntitlements

        // 1. 剔除不支持项
        for k in strippedKeys { ents.removeValue(forKey: k) }

        // 2. 同步 application-identifier
        ents["application-identifier"] = "\(teamID).\(bundleID)"

        // 3. keychain-access-groups 同步为 Team 前缀
        if let groups = ents["keychain-access-groups"] as? [String], !groups.isEmpty {
            ents["keychain-access-groups"] = ["\(teamID).\(bundleID)"]
        }

        // 4. get-task-allow：开发/免费证书必须 true，企业 in-house 必须 false
        switch kind {
        case .imported:
            // 企业 in-house 描述文件里带的是 false，保持原值；
            // 若原本缺失（ad-hoc 场景常见），默认 false
            if ents["get-task-allow"] == nil { ents["get-task-allow"] = false }
        case .appleIDFree, .appleIDPaid:
            ents["get-task-allow"] = true
        }

        return ents
    }

    /// 序列化为 zsign 可读的 plist 文件
    static func write(_ entitlements: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: entitlements, format: .xml, options: 0
        )
        try data.write(to: url, options: .atomic)
    }

    /// 给人看的差异说明（证书页展示用）
    static func notableKeys(_ ents: [String: Any]) -> [String] {
        let interesting = [
            "get-task-allow",
            "application-identifier",
            "aps-environment",
            "com.apple.developer.associated-domains",
            "com.apple.developer.icloud-services",
            "com.apple.security.application-groups",
        ]
        return interesting.filter { ents[$0] != nil }
    }
}
