//
//  zsig_wrapper.cpp
//  NSKSign
//
//  把 zsign 的 C++ 接口包成纯 C。
//  注意：这里的 Init / SignFolder 参数顺序以 Vendor/zsign/src/zsign.h 为准，
//  首次编译后若报参数不匹配，优先看头文件而不是改这里。
//

#include "zsig_wrapper.h"

#include <cstdio>
#include <cstring>
#include <string>

#include "zsign.h"

namespace {

thread_local char g_lastError[1024] = {0};

void setError(const std::string &msg) {
    std::snprintf(g_lastError, sizeof(g_lastError), "%s", msg.c_str());
}

void clearError() {
    g_lastError[0] = '\0';
}

}  // namespace

const char *zsig_last_error(void) {
    return g_lastError;
}

int zsig_sign_folder(const char *appPath,
                     const char *p12Path,
                     const char *p12Password,
                     const char *provisionPath,
                     const char *entitlementsPath) {
    clearError();

    if (appPath == nullptr || p12Path == nullptr || provisionPath == nullptr) {
        setError("参数缺失：appPath / p12Path / provisionPath 不能为空");
        return 0;
    }

    ZSignAsset asset;
    const std::string password = (p12Password != nullptr) ? p12Password : "";
    const std::string provPath = provisionPath;
    const std::string certPath = p12Path;

    // 只加载证书与描述文件，不直接签
    if (!asset.Init(certPath, password, provPath)) {
        setError("加载证书或描述文件失败（密码错误 / 证书与描述文件不匹配）");
        return 0;
    }

    const std::string appDir = appPath;
    const std::string entPath = (entitlementsPath != nullptr) ? entitlementsPath : "";

    if (!asset.SignFolder(appDir, entPath)) {
        setError("zsign 签名过程失败（常见原因：二进制被加固 / 架构不支持 / 缺少 dylib）");
        return 0;
    }

    return 1;
}
