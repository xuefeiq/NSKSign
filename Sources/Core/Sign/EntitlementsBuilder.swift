import Foundation

/// 生成重签时注入的 entitlements。
///
/// ## 铁律（来自真实已签名样本的解剖结论）
///
/// 对比 `全能签_27.3` 与 `轻松签_5.0.2` 两个能装机的样本，得到的结论：
///
/// ```
/// 描述文件 application-identifier = 8WS935F83D.com.severance.mobile.yuhsGW
/// 描述文件 team-identifier        = Y8PWC7RPQM      ← 两个前缀根本不同！
/// 签名后 CodeDirectory.identifier = signall.nuosike.sign   （= 新 Bundle ID）
/// 签名后 CodeDirectory.teamID     = Y8PWC7RPQM
/// 签名后内嵌 entitlements         = 与描述文件 Entitlements 逐字节一致，一个 key 都不差
/// ```
///
/// 由此得出三条必须遵守的规则：
///
/// 1. **entitlements 原样照抄描述文件**。不要自己拼 `teamID.bundleID` 塞进
///    `application-identifier` —— 样本里这两个值的前缀不同，用 teamID 去拼
///    必然写出 `Y8PWC7RPQM.xxx`，与描述文件声明的 AppID 对不上，装机直接
///    「无法验证 App」。这是曾经写错过的真实 bug。
/// 2. `teamID` 只用于 CodeDirectory 的 teamID 字段，不参与 entitlements 拼接。
/// 3. 只有描述文件的 AppID 是**通配**（`PREFIX.*`）时，才把后缀替换成目标 Bundle ID。
///
/// 另：真正签名走的是 zsign（见 zsig_wrapper.cpp）。本轮对齐全能签金标准已确认：
/// 内嵌 XML entitlements（slot 5）与 DER entitlements（slot 7）都直接取这里生成的 plist，
/// CD 哈希对象是含 8 字节 blob 头的完整 slot（不是裸 XML），DER 条目顺序跟随 plist key 顺序。
///

enum EntitlementsBuilder {

    /// 必须剔除的 key。
    ///
    /// 只留一个：`beta-reports-active` 是 TestFlight 专用，非 TestFlight 渠道安装
    /// 会因签名与描述文件 entitlements 失配而失败。其余 key 一律照抄。
    static let strippedKeys: Set<String> = [
        "beta-reports-active",
    ]

    /// 决定最终写进包里的 Bundle ID
    ///
    /// 规则（按证据）：
    /// 1. 用户显式指定 → 用它
    /// 2. 企业签（in-house，不限设备）→ **保留 IPA 原本的 Bundle ID**。
    ///    样本证明：`signall.nuosike.sign` 与描述文件 AppID 后缀
    ///    `com.severance.mobile.yuhsGW` 完全不同，照样能装能跑。
    /// 3. ad-hoc / 开发描述文件（绑了 UDID）→ 若 AppID 非通配，**必须**用 AppID 后缀，
    ///    否则系统按 AppID 匹配失败。
    static func resolveBundleID(
        original: String,
        provisionEntitlements: [String: Any],
        userSpecified: String?,
        isInHouse: Bool = true
    ) -> String {
        if let u = userSpecified, !u.trimmingCharacters(in: .whitespaces).isEmpty {
            return u.trimmingCharacters(in: .whitespaces)
        }

        if isInHouse {
            return original
        }

        if let appID = provisionEntitlements["application-identifier"] as? String {
            let parts = appID.split(separator: ".", maxSplits: 1)
            if parts.count == 2 {
                let suffix = String(parts[1])
                if !suffix.contains("*") {
                    return suffix          // 绑定具体 AppID，必须跟随
                }
            }
        }
        return original
    }

    /// 取 AppID 的前缀（Team 前缀），用于通配替换
    private static func appIDPrefix(_ ents: [String: Any]) -> String? {
        guard let appID = ents["application-identifier"] as? String else { return nil }
        let parts = appID.split(separator: ".", maxSplits: 1)
        return parts.count == 2 ? String(parts[0]) : nil
    }

    /// 构造最终 entitlements
    static func build(
        from provisionEntitlements: [String: Any],
        teamID: String,
        bundleID: String,
        kind: CertKind,
        isInHouse: Bool = true
    ) -> [String: Any] {
        var ents = provisionEntitlements

        // 1. 只剔除已知会坏事的 key
        for k in strippedKeys { ents.removeValue(forKey: k) }

        // 2. application-identifier：照抄；只有通配才替换后缀
        let prefix = appIDPrefix(provisionEntitlements)
        if let appID = provisionEntitlements["application-identifier"] as? String,
           let p = prefix {
            let suffix = String(appID.dropFirst(p.count + 1))
            if suffix.contains("*") {
                // PREFIX.* → PREFIX.<bundleID>
                ents["application-identifier"] = "\(p).\(bundleID)"
            } else {
                // 具体 AppID：原样保留（企业签的关键行为）
                ents["application-identifier"] = appID
            }
        } else {
            // 描述文件没写 application-identifier（极少见）才兜底拼
            ents["application-identifier"] = "\(teamID).\(bundleID)"
        }

        // 3. keychain-access-groups：通配项的前缀跟随 AppID 前缀，非通配项（如
        //    com.apple.token）原样保留。绝不整体重写成单个 teamID.bundleID。
        if let groups = ents["keychain-access-groups"] as? [String], !groups.isEmpty {
            if let p = prefix {
                ents["keychain-access-groups"] = groups.map { g -> String in
                    g.hasSuffix(".*") ? "\(p).*" : g
                }
            }
        }

        // 4. get-task-allow：开发/免费证书必须 true，企业 in-house 必须 false
        switch kind {
        case .imported:
            // 企业 in-house 描述文件里带的是 false，保持原值；
            // 若原本缺失（ad-hoc 场景常见），按是否 in-house 定
            if ents["get-task-allow"] == nil {
                ents["get-task-allow"] = isInHouse ? false : true
            }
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

    /// 自检：签名用的 entitlements 与描述文件是否"该一致的都一致"
    ///
    /// 返回问题列表，空数组表示通过。装机前跑一遍能省掉大量「无法验证 App」的排查。
    static func validate(
        signed: [String: Any],
        provision: [String: Any]
    ) -> [String] {
        var problems: [String] = []

        let signedAppID = signed["application-identifier"] as? String
        let provAppID = provision["application-identifier"] as? String

        if let provAppID {
            let parts = provAppID.split(separator: ".", maxSplits: 1)
            let isWildcard = parts.count == 2 && String(parts[1]).contains("*")

            if !isWildcard {
                // 非通配：必须完全一致
                if signedAppID != provAppID {
                    problems.append(
                        "application-identifier 不一致：签名=\(signedAppID ?? "nil")，描述文件=\(provAppID)"
                    )
                }
            } else if let signedAppID, let p = parts.first {
                // 通配：前缀必须一致
                if !signedAppID.hasPrefix("\(p).") {
                    problems.append(
                        "application-identifier 前缀与描述文件 AppID 前缀不符：签名=\(signedAppID)，应以前缀 \(p). 开头"
                    )
                }
            }
        }

        // 描述文件声明的 team-identifier 若存在，必须一致
        if let t = provision["com.apple.developer.team-identifier"] as? String,
           let st = signed["com.apple.developer.team-identifier"] as? String,
           t != st {
            problems.append("com.apple.developer.team-identifier 不一致：签名=\(st)，描述文件=\(t)")
        }

        // 描述文件有的 key，签名里不能凭空多出（除剥离项与按证书类型补的 get-task-allow）
        for (k, _) in signed where provision[k] == nil {
            if !strippedKeys.contains(k) && k != "get-task-allow" {
                problems.append("签名多出了描述文件里没有的 key：\(k)")
            }
        }

        return problems
    }
}
