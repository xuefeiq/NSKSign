import Foundation

/// 证书提供层协议。两种签名方式都实现它，签名引擎只依赖这个协议。
protocol CertProvider {
    /// 准备一份可直接用于签名的证书产物
    func prepare(context: SignContext) async throws -> CertBundle
}

/// 一次签名请求的输入
struct SignContext {
    var ipaURL: URL
    var udid: String
    var bundleID: String?          // nil = 沿用 IPA 原有
    var displayName: String?
    var appleID: String?
    var applePassword: String?
    var twoFactorCode: String?
}

enum CertError: LocalizedError {
    case p12PasswordWrong
    case profileUnreadable(String)
    case profileExpired(Date)
    case certProfileMismatch
    case deviceNotInProfile
    case inHouseNotSupported
    case notImplemented(String)

    var errorDescription: String? {
        switch self {
        case .p12PasswordWrong:
            return "p12 密码错误，或文件不是有效的 PKCS#12 证书"
        case .profileUnreadable(let why):
            return "描述文件解析失败：\(why)"
        case .profileExpired(let d):
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            return "描述文件已于 \(f.string(from: d)) 过期，请更换"
        case .certProfileMismatch:
            return "证书与描述文件不匹配：描述文件里没有这张证书的签名"
        case .deviceNotInProfile:
            return "此描述文件不包含本机 UDID，安装后无法打开，请更换证书"
        case .inHouseNotSupported:
            return "企业 in-house 证书暂不支持该操作"
        case .notImplemented(let what):
            return "\(what) 尚未实现"
        }
    }
}
