//
//  ZSignBridge.h
//  NSKSign
//
//  zsign 内核的 Objective-C 门面。Swift 层只依赖这个头文件。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZSignBridge : NSObject

/// 从 .mobileprovision（CMS/PKCS7）里解出内层 plist 原始字节。失败返回 nil。
+ (nullable NSData *)provisionContentFromData:(NSData *)data;

/// 解析 DER 证书的 subject / 有效期。
/// 返回的键：teamID(OU) commonName(CN) organization(O) serial notBefore notAfter
/// notBefore / notAfter 是 NSNumber（Unix 时间戳，秒）。
/// 用 OpenSSL 解，避开 iOS 上不存在的 SecCertificateCopyValues。
+ (nullable NSDictionary<NSString *, id> *)certificateInfoFromDER:(NSData *)der;

/// 对解包后的 .app 目录签名（原地修改）。
+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)p12Password
        provisionPath:(NSString *)provisionPath
     entitlementsPath:(NSString *)entitlementsPath
                error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
