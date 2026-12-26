import Foundation

/// 生成 iOS OTA 安装用的 manifest.plist，并给出 itms-services 链接。
///
/// 公网分发约束（真机验证）：
/// - `ipaURL` 以及 manifest 自身的下载地址，都必须是 iPhone 能访问的受信 HTTPS；
/// - 不能用 127.0.0.1：itms-services 由系统 installd 发起下载，它的回环不指向
///   App 沙盒，且跳到桌面后 App 内的本地 HTTP 服务会随应用挂起；
/// - IPA 下载地址需要支持 Range 续传。
///
/// 因此签名成品要先上传到对象存储 / 静态托管 / 公网服务器，再生成并托管 manifest，
/// 最后用 ``itmsURL(manifestURL:)`` 唤起系统安装。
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
