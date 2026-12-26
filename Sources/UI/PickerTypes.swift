import UniformTypeIdentifiers

/// 文件选择器允许的类型。
///
/// 注意：不能只写 `[.archive]` 或 `[.data]`——`.ipa` 在部分 iOS 版本上没有被
/// 系统识别成 archive，会在“文件”选择器里变灰选不了。这里把通用类型、扩展名
/// 反查出来的 UTI、以及 IPA 的历史 UTI 全部列上，并在 Info.plist 里声明
/// UTImportedTypeDeclarations（com.apple.itunes.ipa），双保险。
enum PickerTypes {

    /// IPA 安装包
    static let ipa: [UTType] = unique([
        .item,
        .data,
        .archive,
        .zip,
        UTType(filenameExtension: "ipa"),
        UTType("com.apple.itunes.ipa"),
    ])

    /// p12 / pfx 证书
    static let p12: [UTType] = unique([
        .item,
        .data,
        UTType(filenameExtension: "p12"),
        UTType(filenameExtension: "pfx"),
        UTType("com.rsa.pkcs-12"),
    ])

    /// mobileprovision 描述文件
    static let provision: [UTType] = unique([
        .item,
        .data,
        UTType(filenameExtension: "mobileprovision"),
        UTType("com.apple.mobileprovision"),
    ])

    private static func unique(_ types: [UTType?]) -> [UTType] {
        var seen = Set<String>()
        var out: [UTType] = []
        for t in types.compactMap({ $0 }) {
            if seen.insert(t.identifier).inserted {
                out.append(t)
            }
        }
        return out
    }
}
