# 云 Mac 上机手册

没有实机 Mac 时，编译这套东西需要一台租来的 macOS。本手册只说能落地的做法。

---

## 一、先搞清楚要求

| 项 | 要求 | 为什么 |
|---|---|---|
| macOS 版本 | 13 或更新（推荐 14） | Xcode 15+ 的最低要求 |
| Xcode | 15.0 以上（带 iOS 17 SDK） | 我们要设 target iOS 16，需要 ≥16 的 SDK |
| CPU / 内存 | ≥ 4 核 / 8GB | 编 OpenSSL 吃 CPU，2 核会编到天荒地老 |
| 磁盘 | ≥ 50GB 可用 | Xcode 本体约 10-15GB，加编译中间产物 |
| 权限 | 要有 **sudo** | Homebrew 安装需要 |
| 访问方式 | SSH 或 VNC/屏幕共享 | 装 Xcode、跑脚本都要 |
| 网络 | 能访问 github.com / openssl.org / Homebrew | 拉源码和依赖 |

> **最关键的一条：租之前确认镜像里是否预装了 Xcode。**
> 纯命令行的 Linux 式体验不行——Xcode 只能从 App Store 或 developer.apple.com 拿，需要 Apple ID，没 GUI 会很痛苦。

---

## 二、可选的服务商

| 服务商 | 形态 | 大致价格 | 优点 | 注意 |
|---|---|---|---|---|
| **MacStadium** | 专用 Mac mini，按月/按小时 | 较高 | 专业、稳定，镜像预装 Xcode | 按小时计价不便宜 |
| **MacinCloud** | 按小时/按月 | 中 | 有现成 Xcode 环境，上手最快 | 按小时要记得关机计费 |
| **Scaleway**（Mac mini M1） | 按小时 | 较低 | 欧洲机房，性价比好 | 国内延迟高，但编译不需要低延迟 |
| **AWS EC2 `mac2.metal`** | 按小时 | 较高 | 弹性好 | **最少按 24 小时计费**，短期用完就删不划算 |

实操建议：

- **只想赶紧把 M1 编出来验证** → MacinCloud 按小时，开 2-3 小时够
- **打算长期做这个项目（后面还有 M2/M3）** → Scaleway 包月，或直接买二手 Mac mini M1（2000-2500 元，三四个月回本）

---

## 三、上机流程（租到机器后照着做）

### 第 1 步：确认环境

```bash
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
```

第一条要能输出版本号，第二条要输出 16.0 以上。缺 Xcode 就先装。

### 第 2 步：拉代码

仓库是 public，不需要配凭证：

```bash
git clone https://github.com/xuefeiq/NSKSign.git
cd NSKSign
```

### 第 3 步：一键跑

```bash
chmod +x scripts/*.sh
./scripts/bootstrap-mac.sh
```

这个脚本会依次做五件事：环境体检 → 装 xcodegen → 编 zsign+OpenSSL → 生成工程 → 编译 App。

首次大约 **10-15 分钟**（OpenSSL 占大头）。成功的话最后会打印 `✅ 编译通过` 和 `.app` 路径。

### 第 4 步：真机运行（可选）

编译通过只证明代码能过。要能装到手机上，得在 Xcode 里：

1. 打开 `NSKSign.xcodeproj`
2. Signing & Capabilities → Team 选你的 Apple ID
3. Bundle Identifier 改成你自己的（如 `com.你的名字.nsksign`）
4. 连真机，Run

---

## 四、已知要现场对齐的地方（大概率会碰到）

### 1. `zsig_wrapper.cpp` 的 zsign 接口签名

这是我最不确定的一处。代码里是这样调的：

```cpp
if (!asset.Init(certPath, password, provPath)) { ... }
if (!asset.SignFolder(appDir, entPath)) { ... }
```

这是按 zsign 主线 README 的示例写的，**没有跟真实头文件核对过**。zsign 的真实签名可能参数更多（比如 `Init` 要 8 个参数、`SignFolder` 要 bundleId/version/dylibs 等）。

好在 `build-zsign.sh` 会先把真实声明打出来：

```
==> zsign 真实接口声明（用于核对 Sources/Bridge/zsig_wrapper.cpp）
```

看到实际声明后，直接改 `Sources/Bridge/zsig_wrapper.cpp` 里那两个调用即可，其他代码不用动（都隔离在这一层）。

### 2. 头文件名

`zsig_wrapper.cpp` 里 include 的是 `"zsign.h"`。如果 zsign 实际提供的是 `zsign.hpp`，把 include 改成：

```cpp
#if __has_include("zsign.hpp")
#include "zsign.hpp"
#elif __has_include("zsign.h")
#include "zsign.h"
#else
#error "找不到 zsign 头文件"
#endif
```

### 3. OpenSSL 的 `no-asm`

脚本里关掉了汇编优化（`no-asm`）。原因：iOS arm64 的汇编配置容易因 Xcode 版本差异报错。用 C 实现只是慢一点，对签名这种低频操作完全够用。

---

## 五、成本控制

- 按小时计费的服务（MacinCloud / Scaleway）**用完立刻关机**，别挂着
- AWS `mac2.metal` 最少算 24 小时（约 15-16 美元），只验证一次的话不划算
- 编译产物 `Vendor/libzsign.a` 已经 gitignore，不会被误提交
- 同一次开机里把「编译 + 真机跑通」一口气做完，别分两次开机

---

## 六、如果脚本报错怎么排查

| 现象 | 原因 | 解法 |
|---|---|---|
| `Configure` 报 unknown target | OpenSSL 版本与目标名不匹配 | 手动跑 `./Configure LIST \| grep ios` 看可用目标 |
| zsign 编译报找不到 `.h` | 目录结构与预期不同 | 看脚本打印的实际目录结构 |
| `libtool: file not found` | 某个 `.o` 没生成 | 往上翻编译日志找第一个失败的文件 |
| 链接报 `zsig_sign_folder` 未定义 | wrapper 没编进去 | 跑 `nm Vendor/libzsign.a \| grep zsig` 确认 |
| 链接报 openssl 符号重复 | 静态库重复链接 | 确认 `OTHER_LDFLAGS` 只 `-force_load` 一次 |
| Xcode 报 `Signing for "NSKSign" requires a development team` | 没配签名 | 脚本已加 `CODE_SIGNING_ALLOWED=NO`，真机跑时再配 |
