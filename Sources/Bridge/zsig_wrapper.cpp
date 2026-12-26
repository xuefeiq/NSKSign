//
//  zsig_wrapper.cpp
//  WYSign
//
//  把 zsign 的 C++ 接口包成纯 C，供 Swift / ObjC++ 调用。
//
//  API 以 Vendored zsign 源码为准（third_party/zsign-master，即 zhlynn/zsign）：
//    - 没有 zsign.h；需要 include "openssl.h"（ZSignAsset）与 "bundle.h"（ZBundle）
//    - ZSignAsset::Init(certFile, pKeyFile, provFile, entitleFile, password,
//                       bAdhoc, bSHA256Only, bSingleBinary)
//    - ZBundle::SignFolder(pSignAsset, folder, bundleId, bundleVersion, displayName,
//                          arrInjectDylibs, arrRemoveDylibNames,
//                          bForce, bWeakInject, bEnableCache, bRemoveProvision)
//

#include "zsig_wrapper.h"

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include <openssl/err.h>
#include <openssl/provider.h>

#include "bundle.h"
#include "openssl.h"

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
                     const char *entitlementsPath,
                     const char *bundleId) {
    clearError();

    if (appPath == nullptr || p12Path == nullptr || provisionPath == nullptr) {
        setError("参数缺失：appPath / p12Path / provisionPath 不能为空");
        return 0;
    }

    const std::string password = (p12Password != nullptr) ? p12Password : "";
    const std::string entPath = (entitlementsPath != nullptr) ? entitlementsPath : "";
    const std::string newBundleId = (bundleId != nullptr) ? bundleId : "";

    ZSignAsset asset;
    // p12 作为私钥/PKCS12 文件传入（strPKeyFile）；strCertFile 传空，
    // Init 会自己从 p12 或描述文件的 DeveloperCertificates 里取配对证书。
    // bAdhoc=false、bSHA256Only=false（同时写 SHA1 主 CD + SHA256 备用 CD）、
    // bSingleBinary=false（整个 .app 目录，含 PlugIns/Frameworks）。
    ERR_clear_error();
    // 显式加载 default + legacy provider；legacy 提供 RC2-40 等旧 p12 算法（STATIC_LEGACY 内建）
    void *provDef = OSSL_PROVIDER_load(nullptr, "default");
    void *provLeg = OSSL_PROVIDER_load(nullptr, "legacy");
    std::string provStatus = std::string("default=") + (provDef ? "ok" : "null") +
                             ", legacy=" + (provLeg ? "ok" : "null");
    ERR_clear_error();  // 清掉 provider 探测产生的错误，避免混进后续真实错误
    if (!asset.Init("",
                    p12Path,
                    provisionPath,
                    entPath,
                    password,
                    false,
                    false,
                    false)) {
        std::string detail = provStatus + " | ";
        unsigned long e = 0;
        while ((e = ERR_get_error()) != 0) {
            char buf[256] = {0};
            ERR_error_string_n(e, buf, sizeof(buf));
            if (detail.size() > provStatus.size() + 3) detail += "; ";
            detail += buf;
        }
        if (detail == provStatus + " | ") detail += "无 OpenSSL 错误详情（请检查描述文件是否有效）";
        setError("加载证书或描述文件失败 [详情: " + detail + "]");
        return 0;
    }

    ZBundle bundle;
    const std::vector<std::string> noInject;
    const std::vector<std::string> noRemove;

    // 参数顺序（必须与 bundle.h 一致）：
    //   SignFolder(pSignAsset, strFolder, strBundleId, strBundleVersion, strDisplayName,
    //              arrDylibFiles, arrRemoveDylibNames, bForce, bWeakInject,
    //              bEnableCache, bRemoveProvision)
    // bForce=true：即便包里还有旧签名也强制重签；
    // bEnableCache=false：不写 ./.zsign_cache（iOS 沙盒当前目录不可写）；
    // bRemoveProvision=false：保留 embedded.mobileprovision。
    const bool ok = bundle.SignFolder(&asset,
                                      appPath,
                                      newBundleId,
                                      "",
                                      "",
                                      noInject,
                                      noRemove,
                                      true,
                                      false,
                                      false,
                                      false);
    if (!ok) {
        setError("zsign 签名过程失败（常见原因：二进制被加固 / 架构不支持 / 缺少 dylib）");
        return 0;
    }

    return 1;
}
