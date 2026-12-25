import Foundation

/// .mobileprovision 解析结果
struct MobileProvisionInfo {
    var name: String
    var teamID: String
    var teamName: String
    var appIDName: String
    var creationDate: Date?
    var expirationDate: Date?
    /// nil 表示 in-house（不限设备）
    var provisionedDevices: [String]?
    var entitlements: [String: Any]
    var isInHouse: Bool
    /// 描述文件内声明的开发者证书（DER 原文）
    var developerCertificates: [Data]
}

/// 解析 .mobileprovision
///
/// 文件本身是 CMS(PKCS7) SignedData 包裹的 plist。
/// iOS 的 Security.framework 不提供 CMS 解码，所以走桥接层用 OpenSSL 解出裸内容。
enum MobileProvisionParser {

    static func parse(url: URL) throws -> MobileProvisionInfo {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CertError.profileUnreadable("读不到文件：\(error.localizedDescription)")
        }
        return try parse(data: data)
    }

    static func parse(data: Data) throws -> MobileProvisionInfo {
        // 1. 解 CMS，拿到 plist 原始字节
        var plistData = ZSignBridge.provisionContent(from: data)

        // 2. 桥接层失败时兜底：有些描述文件 plist 是明文嵌在里面的
        if plistData == nil {
            plistData = extractPlainPlist(from: data)
        }
        guard let content = plistData else {
            throw CertError.profileUnreadable("无法解出 CMS 内容")
        }

        // 3. 反序列化
        guard let obj = try? PropertyListSerialization.propertyList(
            from: content, options: [], format: nil
        ), let dict = obj as? [String: Any] else {
            throw CertError.profileUnreadable("内容不是有效 plist")
        }

        let ents = dict["Entitlements"] as? [String: Any] ?? [:]

        // application-identifier 形如 "ABCDE12345.com.foo.bar"
        var teamID = (dict["TeamIdentifier"] as? [String])?.first ?? ""
        var bundlePrefix = ""
        if let appID = ents["application-identifier"] as? String {
            let parts = appID.split(separator: ".", maxSplits: 1)
            if teamID.isEmpty, let first = parts.first {
                teamID = String(first)
            }
            if parts.count > 1 {
                bundlePrefix = String(parts[1])
            }
        }

        let isInHouse = (dict["ProvisionsAllDevices"] as? Bool) == true
        // in-house 描述文件里 ProvisionedDevices 为空或缺省
        let devices = dict["ProvisionedDevices"] as? [String]
        let effectiveDevices: [String]? = (isInHouse || (devices?.isEmpty ?? true)) ? nil : devices

        let certs = (dict["DeveloperCertificates"] as? [Data]) ?? []

        return MobileProvisionInfo(
            name: dict["Name"] as? String ?? "未命名描述文件",
            teamID: teamID,
            teamName: dict["TeamName"] as? String ?? "",
            appIDName: dict["AppIDName"] as? String ?? "",
            creationDate: dict["CreationDate"] as? Date,
            expirationDate: dict["ExpirationDate"] as? Date,
            provisionedDevices: effectiveDevices,
            entitlements: ents,
            isInHouse: isInHouse,
            developerCertificates: certs
        )
    }

    /// 兜底：在二进制里找 <?xml ... </plist> 片段
    private static func extractPlainPlist(from data: Data) -> Data? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8),
                                   in: start.lowerBound..<data.endIndex) else {
            return nil
        }
        return data.subdata(in: start.lowerBound..<end.upperBound)
    }
}
