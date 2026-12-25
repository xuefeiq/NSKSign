import Foundation
import Security

/// p12 证书检查。
///
/// 注意：SecCertificateCopyValues 与 kSecOIDX509V1* 是 macOS 专有，iOS 上不存在。
/// 所以证书字段解析交给桥接层用 OpenSSL 做。iOS 可用的只有：
///   SecPKCS12Import / SecIdentityCopyCertificate / SecCertificateCopyData
///   SecCertificateCopySubjectSummary
enum P12Inspector {

    struct Info {
        var teamID: String        // OU
        var commonName: String    // CN，如 "iPhone Distribution: XXX Co., Ltd."
        var organization: String  // O
        var serialNumber: String
        var notBefore: Date?
        var notAfter: Date?
        var certificateDER: Data
    }

    static func inspect(p12 url: URL, password: String) throws -> (Info, SecIdentity) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CertError.p12PasswordWrong
        }

        var items: CFArray?
        let opts = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(data as CFData, opts, &items)
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let first = arr.first,
              let identityAny = first[kSecImportItemIdentity as String] else {
            throw CertError.p12PasswordWrong
        }
        let identity = identityAny as! SecIdentity

        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        guard let certificate = cert else { throw CertError.p12PasswordWrong }

        let der = SecCertificateCopyData(certificate) as Data
        let info = parse(der: der, certificate: certificate)
        return (info, identity)
    }

    private static func parse(der: Data, certificate: SecCertificate) -> Info {
        var ou = "", cn = "", org = "", serial = ""
        var notBefore: Date?
        var notAfter: Date?

        if let d = ZSignBridge.certificateInfo(fromDER: der) {
            ou = (d["teamID"] as? String) ?? ""
            cn = (d["commonName"] as? String) ?? ""
            org = (d["organization"] as? String) ?? ""
            serial = (d["serial"] as? String) ?? ""

            if let nb = d["notBefore"] as? Double, nb > 0 {
                notBefore = Date(timeIntervalSince1970: nb)
            }
            if let na = d["notAfter"] as? Double, na > 0 {
                notAfter = Date(timeIntervalSince1970: na)
            }
        }

        // 兜底：CN 至少能用系统 API 拿到
        if cn.isEmpty {
            cn = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
        }

        return Info(teamID: ou, commonName: cn, organization: org,
                    serialNumber: serial, notBefore: notBefore, notAfter: notAfter,
                    certificateDER: der)
    }

    /// 校验 p12 里的证书是否被描述文件的 DeveloperCertificates 包含
    static func matches(certificateDER: Data, profileCertificates: [Data]) -> Bool {
        guard !profileCertificates.isEmpty else { return false }
        for c in profileCertificates {
            if c == certificateDER { return true }
            if c.count >= certificateDER.count,
               c.suffix(certificateDER.count) == certificateDER { return true }
        }
        return false
    }
}
