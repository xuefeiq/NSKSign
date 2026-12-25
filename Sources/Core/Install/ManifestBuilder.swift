import Foundation

/// 生成 iOS OTA 安装用的 manifest.plist，并给出 itms-services 链接。
enum ManifestBuilder {

    static func make(
        bundleID: String,
        version: String,
        title: String,
        ipaURL: String,
        iconURL: String? = nil
    ) throws -> Data {
        var assets: [[String: Any]] = [
            ["kind": "software-package", "url": ipaURL]
        ]
        if let icon = iconURL {
            assets.append(["kind": "display-image", "needs-shine": false, "url": icon])
        }

        let payload: [String: Any] = [
            "items": [
                [
                    "assets": assets,
                    "metadata": [
                        "bundle-identifier": bundleID,
                        "bundle-version": version,
                        "kind": "software",
                        "title": title,
                    ],
                ]
            ]
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: payload, format: .xml, options: 0
        )
    }

    /// 把 manifest 地址包成 itms-services 链接
    static func itmsURL(manifestURL: String) -> String {
        let encoded = manifestURL.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed
        ) ?? manifestURL
        return "itms-services://?action=download-manifest&url=\(encoded)"
    }
}
