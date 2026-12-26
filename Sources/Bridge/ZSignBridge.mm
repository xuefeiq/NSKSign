//
//  ZSignBridge.mm
//  NSKSign
//

#import "ZSignBridge.h"

#include <openssl/pkcs7.h>
#include <openssl/bio.h>
#include <openssl/asn1.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/bn.h>

#include <cstring>
#include <ctime>

#include "zsig_wrapper.h"

// ASN1_TIME -> Unix 时间戳
static double TimestampFromASN1Time(const ASN1_TIME *t) {
    if (t == NULL) return 0;
    struct tm tmv;
    std::memset(&tmv, 0, sizeof(tmv));
    if (ASN1_TIME_to_tm(t, &tmv) != 1) return 0;
    time_t epoch = timegm(&tmv);
    if (epoch <= 0) return 0;
    return (double)epoch;
}

// 取 X509 Name 里的某个 NID，拼成 NSString
static NSString *NameField(X509_NAME *name, int nid) {
    if (name == NULL) return @"";
    char buf[1024];
    int n = X509_NAME_get_text_by_NID(name, nid, buf, (int)sizeof(buf));
    if (n <= 0) return @"";
    return [NSString stringWithUTF8String:buf] ?: @"";
}

@implementation ZSignBridge

/// 取 PKCS7 SignedData 的内嵌内容（mobileprovision 的 plist 就在这里）
static NSData *ExtractSignedContent(PKCS7 *p7) {
    if (p7 == NULL) return nil;
    if (!PKCS7_type_is_signed(p7)) return nil;
    if (p7->d.sign == NULL) return nil;
    if (p7->d.sign->contents == NULL) return nil;

    ASN1_TYPE *contents = p7->d.sign->contents;
    if (contents->type != V_ASN1_OCTET_STRING) return nil;

    ASN1_OCTET_STRING *os = contents->value.octet_string;
    if (os == NULL || os->data == NULL || os->length <= 0) return nil;

    return [NSData dataWithBytes:os->data length:(NSUInteger)os->length];
}

+ (NSData *)provisionContentFromData:(NSData *)data {
    if (data.length == 0) return nil;

    BIO *bio = BIO_new_mem_buf(data.bytes, (int)data.length);
    if (bio == NULL) return nil;

    PKCS7 *p7 = d2i_PKCS7_bio(bio, NULL);
    BIO_free(bio);
    if (p7 == NULL) return nil;

    NSData *result = ExtractSignedContent(p7);
    PKCS7_free(p7);
    return result;
}

+ (NSDictionary<NSString *, id> *)certificateInfoFromDER:(NSData *)der {
    if (der.length == 0) return nil;

    const unsigned char *p = (const unsigned char *)der.bytes;
    X509 *x = d2i_X509(NULL, &p, (long)der.length);
    if (x == NULL) return nil;

    NSMutableDictionary<NSString *, id> *out = [NSMutableDictionary dictionary];

    X509_NAME *subject = X509_get_subject_name(x);
    out[@"teamID"]       = NameField(subject, NID_organizationalUnitName);
    out[@"commonName"]   = NameField(subject, NID_commonName);
    out[@"organization"] = NameField(subject, NID_organizationName);

    // 序列号（十六进制）
    ASN1_INTEGER *sn = X509_get_serialNumber(x);
    if (sn != NULL) {
        BIGNUM *bn = ASN1_INTEGER_to_BN(sn, NULL);
        if (bn != NULL) {
            char *hex = BN_bn2hex(bn);
            if (hex != NULL) {
                out[@"serial"] = [NSString stringWithUTF8String:hex] ?: @"";
                OPENSSL_free(hex);
            }
            BN_free(bn);
        }
    }

    out[@"notBefore"] = @(TimestampFromASN1Time(X509_get0_notBefore(x)));
    out[@"notAfter"]  = @(TimestampFromASN1Time(X509_get0_notAfter(x)));

    X509_free(x);
    return out;
}

+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)p12Password
        provisionPath:(NSString *)provisionPath
     entitlementsPath:(NSString *)entitlementsPath
             bundleID:(NSString *)bundleID
                error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];

    if (![fm fileExistsAtPath:appPath]) {
        if (error) *error = [NSError errorWithDomain:@"NSKSign" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"找不到要签名的 .app 目录"}];
        return NO;
    }
    if (![fm fileExistsAtPath:p12Path]) {
        if (error) *error = [NSError errorWithDomain:@"NSKSign" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"找不到 p12 证书文件"}];
        return NO;
    }
    if (![fm fileExistsAtPath:provisionPath]) {
        if (error) *error = [NSError errorWithDomain:@"NSKSign" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"找不到描述文件"}];
        return NO;
    }

    // zsign 内部会做：写 embedded.mobileprovision（主 App）、生成 CodeResources、
    // 逐层签名（appex 先、主 App 后）、Requirements/DER entitlements/CMS。
    // 注意：单证书模式下 zsign 不会给嵌套 appex 写 embedded.mobileprovision，
    //       这一步已由 SignEngine 在调用前先铺好（对齐全能签成功包）。
    int ok = zsig_sign_folder(
        appPath.fileSystemRepresentation,
        p12Path.fileSystemRepresentation,
        (p12Password ?: @"").UTF8String,
        provisionPath.fileSystemRepresentation,
        entitlementsPath ? entitlementsPath.fileSystemRepresentation : NULL,
        bundleID ? bundleID.UTF8String : NULL
    );

    if (ok == 0 && error) {
        const char *msg = zsig_last_error();
        NSString *desc = msg ? [NSString stringWithUTF8String:msg] : @"zsign 签名失败";
        if (desc.length == 0) desc = @"zsign 签名失败";
        *error = [NSError errorWithDomain:@"NSKSign" code:2
            userInfo:@{NSLocalizedDescriptionKey: desc}];
    }
    return ok != 0;
}

@end