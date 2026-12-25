import Foundation
import Security

/// p12 证书检查。iOS 的 SecPKCS12Import 是可用的，不需要 OpenSSL。
enum P12Inspector {

    struct Info {
        var teamID: String        // 从 OU 字段取
        var commonName: String    // 如 "iPhone Distribution: XXX Co., Ltd."
        var organization: String  // O 字段
        var serialNumber: String
        var notBefore: Date?
        var notAfter: Date?
        var certificateDER: Data
    }

    static func inspect(p12 url: URL, password: String) throws -> (Info, SecIdentity) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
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
        let info = parseSubject(from: der, certificate: certificate)
        return (info, identity)
    }

    /// 从证书属性里取 subject 各字段
    private static func parseSubject(from der: Data, certificate: SecCertificate) -> Info {
        var ou = "", cn = "", org = "", serial = ""
        var notBefore: Date?, notAfter: Date?

        if let values = SecCertificateCopyValues(certificate, nil, nil) as? [String: Any] {
            if let sub = values[kSecOIDX509V1SubjectName as String] as? [String: Any],
               let entries = sub[kSecPropertyKeyValue as String] as? [[String: Any]] {
                for e in entries {
                    let label = e[kSecPropertyKeyLabel as String] as? String ?? ""
                    let value = e[kSecPropertyKeyValue as String] as? String ?? ""
                    switch label {
                    case "2.5.4.11": ou = value      // OU
                    case "2.5.4.3": cn = value       // CN
                    case "2.5.4.10": org = value     // O
                    default: break
                    }
                }
            }
            if let sn = values[kSecOIDX509V1SerialNumber as String] as? [String: Any],
               let v = sn[kSecPropertyKeyValue as String] as? String {
                serial = v
            }
            notBefore = dateValue(values[kSecOIDX509V1ValidityNotBefore as String])
            notAfter  = dateValue(values[kSecOIDX509V1ValidityNotAfter as String])
        }

        return Info(teamID: ou, commonName: cn, organization: org,
                    serialNumber: serial, notBefore: notBefore, notAfter: notAfter,
                    certificateDER: der)
    }

    private static func dateValue(_ any: Any?) -> Date? {
        guard let d = any as? [String: Any],
              let v = d[kSecPropertyKeyValue as String] as? Double else { return nil }
        // 苹果这里给的是自 2001-01-01 的秒数（CFAbsoluteTime）
        return Date(timeIntervalSinceReferenceDate: v)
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
