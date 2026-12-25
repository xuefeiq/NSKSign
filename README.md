# NSKSign 客户端（iOS）

手机端 IPA 签名工具。两种签名通道，统一签名内核。

## 能干什么

| 能力 | 状态 |
|---|---|
| 导入 p12 + mobileprovision 签名（企业签 / 个人签） | M1 已写完全流程 |
| 校验证书与描述文件是否配对、是否过期 | ✅ |
| 改 Bundle ID、改显示名、重算 entitlements | ✅ |
| 签完原地打包 + 本地 HTTP 服务提供 itms-services 安装 | ✅ |
| Apple ID 自签（免费 / 付费） | M2 骨架，接口已定 |

## 目录

```
client-ios/
├── project.yml                  XcodeGen 工程定义（iOS 16.0）
├── Sources/
│   ├── App/                     NSKSignApp、AppState
│   ├── UI/                      RootView、SignScreen、CertScreens、SignedListView
│   ├── Core/
│   │   ├── Models/              CertBundle、UDIDValidator
│   │   ├── Cert/                CertProvider、ImportedCertProvider、AppleIDCertProvider、
│   │   │                        MobileProvisionParser、P12Inspector
│   │   ├── Sign/                IPAArchive(zip 读写)、IPA、EntitlementsBuilder、SignEngine
│   │   ├── Install/             LocalHTTPServer、ManifestBuilder
│   │   └── Store/               CertStore、SignedStore
│   └── Bridge/                  ZSignBridge.h/.mm、zsig_wrapper.h/.cpp
├── Vendor/                      编译产物（不入库）
└── scripts/
    ├── build-zsign.sh           交叉编译 zsign + OpenSSL
    └── selfcheck.py             括号配平自检
```

## 构建

```bash
# 1. 编第三方库（必须 macOS）
./scripts/build-zsign.sh

# 2. 生成工程并打开
brew install xcodegen
xcodegen generate
open NSKSign.xcodeproj
```

## 关键设计

- **签名引擎不关心证书来源**。`CertProvider` 只负责交出一份 `CertBundle`，后面 90% 代码两条路完全复用。
- **entitlements 必须从描述文件派生**。多一个 key 就报“无法验证 App”。只有 `application-identifier` 和 `keychain-access-groups` 要跟着 Bundle ID 改。
- **in-house 证书不做 UDID 拦截**。`ProvisionedDevices` 为空或 `ProvisionsAllDevices=true` 时，设备白名单不存在。
- **zip 自己写**。iOS 没有公开 zip API，用 `Compression` framework 的 raw DEFLATE 实现最小读写。
- **安装靠本地 HTTP**。`itms-services` 要求 manifest 与 ipa 可被拉取，所以起一个 127.0.0.1 的小服务。

## 已知限制

- 只支持 arm64 单架构 IPA，未做 fat 剥离。
- 不支持 zip64 与加密 zip。
- 遇到加固 / Swift 混淆过的二进制，zsign 可能失败。
- `zsig_wrapper.cpp` 里 `ZSignAsset::Init` / `SignFolder` 的签名按 zsign 主线示例写，首次真编译可能需要对齐实际头文件。
