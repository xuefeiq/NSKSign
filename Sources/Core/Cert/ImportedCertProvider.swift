import Foundation

/// ① 导入证书通道：企业签 / 个人签 / 共享证书都走这里。全程不联网。
struct ImportedCertProvider: CertProvider {

    let p12URL: URL
    let p12Password: String
    let profileURL: URL
    var alias: String = ""

    // MARK: - 校验

    /// 导入时的校验：证书可用、描述文件没过期、两者配对。
    /// **不检查本机 UDID**——保存时还不知道用户要用哪台设备。
    func validateForImport() throws -> CertBundle {
        let profile = try MobileProvisionParser.parse(url: profileURL)

        if let exp = profile.expirationDate, exp < Date() {
            throw CertError.profileExpired(exp)
        }

        let (cert, _) = try P12Inspector.inspect(p12: p12URL, password: p12Password)

        guard P12Inspector.matches(certificateDER: cert.certificateDER,
                                   profileCertificates: profile.developerCertificates) else {
            throw CertError.certProfileMismatch
        }

        return assemble(profile: profile, cert: cert)
    }

    /// 签名前的校验：在上面基础上追加设备白名单检查
    func validate(udid: String) throws -> CertBundle {
        let bundle = try validateForImport()
        if let devices = bundle.provisionedDevices {
            let target = UDIDValidator.normalize(udid)
            let hit = devices.contains { UDIDValidator.normalize($0) == target }
            guard hit else { throw CertError.deviceNotInProfile }
        }
        return bundle
    }

    // MARK: - 组装

    private func assemble(profile: MobileProvisionInfo,
                          cert: P12Inspector.Info) -> CertBundle {
        var b = CertBundle()
        b.kind = .imported
        b.alias = alias.isEmpty
            ? (profile.teamName.isEmpty ? cert.organization : profile.teamName)
            : alias
        b.teamID = profile.teamID.isEmpty ? cert.teamID : profile.teamID
        b.teamName = profile.teamName.isEmpty ? cert.organization : profile.teamName
        b.bundleIDPrefix = (profile.entitlements["application-identifier"] as? String) ?? ""
        b.creationDate = profile.creationDate
        b.expireAt = profile.expirationDate
        b.provisionedDevices = profile.provisionedDevices
        b.entitlements = profile.entitlements
        b.p12FileName = "cert.p12"
        b.profileFileName = "profile.mobileprovision"
        b.p12Password = p12Password
        return b
    }

    // MARK: - CertProvider

    func prepare(context: SignContext) async throws -> CertBundle {
        try validate(udid: context.udid)
    }
}
