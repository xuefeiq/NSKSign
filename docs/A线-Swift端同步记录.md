# A 线：Windows 端 6 处修复 → Swift 端同步记录

> 背景：M1 在 Windows 用纯 Python 签名器 `tools/sign_ipa.py` 对齐「全能签」成功包，
> 逐字节修掉 6 处差异后真机安装成功。iOS 客户端（NSKSign）走的是内嵌 zsign
> 静态库（`ZSignAsset` + `ZBundle`）路线。本文逐条说明这 6 点在 zsign 里是什么状态、
> Swift 端需要改什么。

## 一、6 处差异逐条对照

| # | 问题（Python 版当初的 bug） | zsign 自身行为 | Swift 端要做的 |
|---|---|---|---|
| 1 | appex 的 CodeDirectory identifier 误用主 App bundle id，slot -1 也没用 appex 自己的 Info.plist | ✅ `ZBundle::SignNode` 对每个节点单独签：`strBundleId`、`strInfoSHA1/256` 都取自该 bundle 自己的 Info.plist；只有 `MH_EXECUTE` 才带 entitlements（`archo.cpp:342-343`） | 无需改 |
| 2 | 嵌套 appex 没有 `embedded.mobileprovision` | ⚠️ **单证书路径不会写**：`ZBundle::SignNode` 里写子 bundle 描述文件的逻辑只在 `m_pSignAssets`（多描述文件列表）时生效（`bundle.cpp:410-425`）；单 `ZSignAsset` 调用时 `m_pSignAssets == NULL`。多描述文件分支还要求 `application-identifier` 后缀与 bundle id 匹配，我们的企业证书（`8WS935F83D.com.severance.mobile.yuhsGW`）对 appex 也不匹配 | **已在 Swift 端补**：`IPAArchive.installProvision(profile:in:)` 在调 zsign 前把描述文件铺进所有 `.appex / .xpc / 嵌套 .app`（`SignEngine` 第 6.1 步） |
| 3 | CodeResources 封存口径 / 逐层封存顺序 | ✅ `GenerateCodeResources` 封存本 bundle 内除主可执行文件、自身 `_CodeSignature/` 外全部文件（含嵌套 appex 二进制与其 CodeResources）；`SignNode` 先递归子节点再签本层 | 无需改（`IPAArchive.cleanSignature` 只负责清旧 `_CodeSignature`） |
| 4 | appex 的 `execSegFlags` 应为 1（CS_EXECSEG_MAIN_BINARY） | ✅ `archo.cpp:380-386`：`MH_EXECUTE` 一律置 `CS_EXECSEG_MAIN_BINARY`；若 entitlements 里 `get-task-allow=true` 再加 `ALLOW_UNSIGNED` | 无需改（企业证书 `get-task-allow=false`，不会误加） |
| 5 | `codeLimit64` 为 0（codeLimit 在 32 位内时） | ✅ `signing.cpp:492-494 / 534-539`：`execSegBase=0`、`codeLimit64` 仅在需要时写 | 无需改 |
| 6 | Requirements 用 zsign `SlotBuildRequirements` 格式；DER entitlements 保持 plist 原序 | ✅ `archo.cpp:341-343` 调 `ZSign::SlotBuildRequirements(strBundleId, m_strSubjectCN, …)`、`SlotBuildEntitlements`、`SlotBuildDerEntitlements`（读的是 `m_strEntitleData`，即我们传入的 entitlements 文件） | 无需改；注意 DER 条目顺序跟随 entitlements plist 的 key 顺序，iOS 按 key 解析不校验顺序（金标准也是 plist 原序） |

结论：6 处里只有 **第 2 点** 需要 Swift 端动手；其余 5 点换到 zsign 内核后天然正确——
因为「全能签」本身也是 zsign 内核，金标准字节就是 zsign 产物。

## 二、这一轮实际改了什么

1. **`Sources/Bridge/zsig_wrapper.cpp`（重写）**
   原版按不存在的 `zsign.h` 写的：`ZSignAsset::Init(cert, password, prov)` 三参 +
   `asset.SignFolder(appDir, entPath)` —— 真实 zsign 没有这两个签名，必然编译失败。
   改为真实接口：
   - `ZSignAsset::Init(""(certFile), p12Path(pKeyFile), provPath, entPath, password, bAdhoc=false, bSHA256Only=false, bSingleBinary=false)`
   - `ZBundle::SignFolder(&asset, appDir, bundleId, "", "", {}, {}, bForce=true, bWeakInject=false, bEnableCache=false, bRemoveProvision=false)`
   - 头文件：`#include "bundle.h"` + `#include "openssl.h"`（zsign 没有 `zsign.h`）
2. **`zsig_wrapper.h` / `ZSignBridge.h/.mm`**：新增 `bundleID` 参数（传 nil 表示不改包内 Bundle ID）。
3. **`SignEngine.swift`**
   - 需要改 Bundle ID 时不再由 Swift 先改 Info.plist：zsign 的 `ModifyBundleInfo` 把调用时
     Info.plist 里的值当"旧 ID"去改 `PlugIns/*.appex` 的 bundle id 前缀，Swift 先改会让
     zsign 看到的旧 ID == 新 ID，appex 前缀改不动。统一交给 zsign（传 `bundleID`）。
   - 调 zsign 前先 `IPAArchive.installProvision`（对应上面第 2 点）。
4. **`IPA.swift`**：新增 `installProvision(profile:in:)`。
5. **`EntitlementsBuilder.swift`**：`validate` 的"多出 key"检查放行 `get-task-allow`
   （`build()` 会按证书类型在没有时补它，原来的检查会误报）。
6. **`scripts/build-zsign.sh`**
   - 补编 `src/third-party/minizip/*.c`（排除 iowin32.c / mztools.c）与 `src/third-party/zlib/*.c`（排除 gz*）——原脚本只编 `*.cpp`，链接会缺 zip/unzip/inflate；
   - 头文件改为把 `src/*.h` + `src/common/*.h` 平铺复制到 `Vendor/include/zsign/`（原脚本拷的 `zsign.h/zsign.hpp` 不存在；也不能和 OpenSSL 的 `sha.h` 混放）。
7. **`project.yml`**：`HEADER_SEARCH_PATHS` 增加 `$(SRCROOT)/Vendor/include/zsign`。
8. **`.github/workflows/full-build.yml`（新增）**：云 Mac 完整构建 workflow——
   编 OpenSSL+zsign → `xcodegen generate` → `xcodebuild`（`CODE_SIGNING_ALLOWED=NO`）→
   打成 `NSKSign-unsigned.ipa` → 传 artifact + 发布 GitHub Release（公开可下载）。
   拿到 unsigned IPA 后回 Windows 用 `tools/sign_ipa.py` + 企业证书签名即可 OTA 装机。

## 三、还没验证的

- zsig_wrapper.cpp 对真实 zsign 头文件的编译，需要等云 Mac runner 出结果。
- `xcodebuild` 出来的 NSKSign.app 若带 `Frameworks/*.dylib`（例如 Swift 标准库），
  Windows 端 `tools/sign_ipa.py` 目前把非 bundle 的 Mach-O 当主 App 一部分签，
  需要补 dylib 独立签名（identifier = LC_ID_DYLIB 名、无 entitlements）。
  iOS 16 起 Swift 运行时在系统里，若 build 产物没有 Frameworks，则可直接签。