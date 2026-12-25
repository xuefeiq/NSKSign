//
//  zsig_wrapper.h
//  NSKSign
//
//  纯 C 接口，隔离 zsign 的 C++ 依赖。
//

#ifndef ZSIG_WRAPPER_H
#define ZSIG_WRAPPER_H

#ifdef __cplusplus
extern "C" {
#endif

/// 成功返回 1，失败返回 0。失败原因用 zsig_last_error() 取。
int zsig_sign_folder(const char *appPath,
                     const char *p12Path,
                     const char *p12Password,
                     const char *provisionPath,
                     const char *entitlementsPath);

/// 最近一次失败的描述（线程局部，指向静态缓冲区，不要 free）
const char *zsig_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* ZSIG_WRAPPER_H */
