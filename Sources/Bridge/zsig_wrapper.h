//
//  zsig_wrapper.h
//  WYSign
//
//  纯 C 接口，隔离 zsign 的 C++ 依赖。
//

#ifndef ZSIG_WRAPPER_H
#define ZSIG_WRAPPER_H

#ifdef __cplusplus
extern "C" {
#endif

/// 对解包后的 .app（或 .appex）目录原地重签。
///   appPath          .app 目录路径
///   p12Path          .p12 证书+私钥
///   p12Password      p12 密码（可为 NULL）
///   provisionPath    .mobileprovision
///   entitlementsPath 由 EntitlementsBuilder 生成的 XML entitlements（可为 NULL）
///   bundleId         目标 Bundle ID；传 NULL/"" 表示保持包内原值（不改 Info.plist）。
///                    传非空值时会同步改写 PlugIns 里嵌套 appex 的 Bundle ID 前缀。
/// 成功返回 1，失败返回 0。失败原因用 zsig_last_error() 取。
int zsig_sign_folder(const char *appPath,
                     const char *p12Path,
                     const char *p12Password,
                     const char *provisionPath,
                     const char *entitlementsPath,
                     const char *bundleId);

/// 最近一次失败的描述（线程局部，指向静态缓冲区，不要 free）
const char *zsig_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* ZSIG_WRAPPER_H */
