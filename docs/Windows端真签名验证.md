# Windows 端真签名验证报告

> 结论：**在没有 Mac / Xcode / zsign 的 Windows 机器上，用纯 Python 完成了企业证书真签名，
> 并通过 11 项密码学自验，全部通过。**

生成时间：2026-12-26

---

## 一、为什么能绕开 Mac

一开始的判断是「签名必须 macOS + Xcode」。这个判断只对了一半：

| 签名需要的 | 是否真的需要 Mac | 说明 |
|---|---|---|
| Apple 的 `codesign` | 不需要 | zsign 从来不用它 |
| iOS SDK | 不需要 | 只签 iOS App 才要编 App，重签名不编 |
| Apple `Security.framework` | 不需要 | zsign 用 OpenSSL |
| Mach-O 结构操作 | 不需要 | 纯字节操作 |
| 页面哈希 / CodeDirectory | 不需要 | SHA256 而已 |
| CMS (PKCS#7) 签名 | 不需要 | OpenSSL 或 `cryptography` 都行 |
| **编出 iOS App 本身** | **需要** | 这才是 Xcode 的不可替代之处 |

所以：**重签名（给已有 IPA 换证书）可以完全脱离 Mac；只有编译你自己的 iOS 客户端才必须 Mac。**

`tools/sign_ipa.py` 就是 zsign 的等价实现，用 `cryptography` 替代 OpenSSL 的 C 接口。

---

## 二、实测结果

输入：`CarWithin-1.2.2-unsigned.ipa`（6.90 MB，未签名）
证书：`先导入.p12` + `后导入.mobileprovision`（HandyGW InHouse 企业证书）
输出：`build/CarWithin-signed.ipa`（7.38 MB）

```
============================================================
签名验证报告
============================================================
✅ LC_CODE_SIGNATURE 存在（offset 16064512, 128659 字节）
✅ CodeDirectory v0x20200, 3922 个代码槽, 5 个特殊槽, pageSize=4096
✅ identifier 与 CFBundleIdentifier 一致：com.hanlinzhou.SameDeviceCarPlayPoC
✅ teamID = Y8PWC7RPQM
✅ 全部 3922 页哈希重算一致 ✔
✅ 特殊槽 -1（Info.plist）哈希一致
✅ 特殊槽 -3（CodeResources）哈希一致
✅ CodeResources 逐文件哈希：检查 33 个，不匹配 0 个
✅ 特殊槽 -5（Entitlements）哈希一致
✅ entitlements 与描述文件完全一致（5 个 key）
✅ CMS 验签：签名者证书 CN=iPhone Distribution: Yonsei Medical Center
============================================================
通过 11 项，失败 0 项
结论：✅ 签名结构自洽，密码学有效
```

**「CMS 验签」这一项是硬证据**：它用证书公钥对 CodeDirectory 的 PKCS#7 签名做了真实验签，
不是看结构像不像，而是数学上对不对。

---

## 三、实现顺序的三个坑（都踩过并修了）

签名不是「算个哈希贴上就行」，顺序错了必然出「页面哈希不匹配」：

### 坑 1：`__LINKEDIT` 的大小改晚了
`LC_CODE_SIGNATURE` 和 `__LINKEDIT` 的 `vmsize/filesize` 都在 load commands 区，
也就是**被页面哈希覆盖的前几页里**。如果算完哈希再去改它，等于自己篡改自己签的内容。
→ 改法：先用一个预留值（512KB）把它们定死，补齐文件到该大小，**再**算哈希。

### 坑 2：`LC_CODE_SIGNATURE` 的 `dataoff/datasize` 回填晚了
同样落在第 0~2 页。回填发生在算哈希之后 → 第 2 页必然失配。
→ 改法：先建一个占位 SuperBlob（哈希全填 0），用它确定 `datasize` 并回填，
再算真哈希、重建 CodeDirectory。因为 CD 的结构长度只跟槽位数有关、跟哈希值无关，
所以长度必然一致（代码里有断言）。

### 坑 3：CodeResources 把 Mach-O 二进制也算进去了
Mach-O 在签名后会被追加签名块、改写 load command，哈希必然变。
→ 改法（**初版结论，已在第三轮被推翻**）：初版以为 Mach-O 二进制不进 CodeResources；
第三轮对金标准逐字节核对后发现：zsign / 全能签 的口径是「逐层封存 + 签名」，
本 bundle 内除主可执行文件和自身 `_CodeSignature/` 外的所有文件（**包括嵌套 appex 的二进制和它的
CodeResources**）都进 CodeResources，只要顺序是内层先签完、外层再封存最终字节即可。详见第三轮。

---

## 四、与金标准样本的差异（初版观察，已在第二、三轮收敛，见文末）

| 项 | 我们签的（初版） | 全能签（金标准） | 评价 |
|---|---|---|---|
| SuperBlob slot 数 | 4 | 6 | 已在第二轮补到 5 个（CD/Req/XML/DER/CMS） |
| CodeDirectory hashType | SHA256 | SHA1 + Alternate(SHA256) | 我们更现代 |
| Alternate CodeDirectory | 无 | 有 | 暂不补（iOS 现代版本不依赖） |
| DER Entitlements (slot 7) | 无 | 有 | 已在第二轮补上 |
| Requirements | 119 字节 | 180 字节 | 已在第三轮对齐 zsign 格式逐字节一致 |
| CMS 大小 | 2141 字节 | 4819 字节 | 已在中间轮补入 Apple WWDR 中间证书 |

### CMS 里没有证书链（已修）

金标准的 CMS 有 4819 字节，因为它带了 `WWDR 中间证书` 和 `Apple Root`。
我们初版只带了叶子证书（p12 里就一张）。

处理：`third_party/certchain/` 放 Apple WWDR 中间证书，`sign_ipa.py` 自动把目录下 `.cer/.crt/.der`
加载进 CMS 证书链。

---

## 五、这次验证证明了什么、没证明什么

| 已证明 | 未证明 |
|---|---|
| 页面哈希、特殊槽、CodeResources 全部自洽 | ~~真机能否装上~~ → 第三轮后已真机安装成功 |
| CMS 签名数学上有效，签名者是企业证书 | 证书是否被 Apple 吊销（共享证书随时可能掉） |
| entitlements 与描述文件完全一致 | appex 的 entitlements 是否被 iOS 接受（第三轮修完 appex 问题后已装成功） |
| Bundle ID / teamID / identifier 都对 | App 运行时的实际行为 |

---

## 六、这套代码的另一个用途

`tools/sign_ipa.py` 是 Swift 端 `ZSignBridge` 的**算法对照实现**。

如果哪天 zsign 交叉编译不顺，或者签出来的包有问题，可以直接用这个 Python 版
对同一个 IPA 跑一遍，逐个 blob 对比字节，就能定位到底是 zsign 的问题还是我们参数的问题。
它相当于一个「不依赖任何第三方签名库」的裁判。

---

## 七、待办（历史清单，状态见下）

- [x] 补 Apple WWDR 中间证书到 CMS
- [ ] 补 Alternate CodeDirectory（SHA1 + SHA256）—— 金标准有，实测不补也能装
- [x] 补 DER entitlements（slot 7）
- [x] 补 DER entitlements 的 ASN.1 编码（iOS 15+ 用）
- [x] 真机装一次（第三轮修完 6 处后安装成功）
- [ ] 把这段逻辑移植进 iOS 客户端时，CMS 部分仍必须走 zsign（iOS 没有 OpenSSL 的 CMS 接口）
- [ ] 把 6 处修复同步进 Swift 端（见主文档 A 线）

---

## 八、证书有效期提醒

```
描述文件 HandyGW InHouse 到期：2027-01-19   剩余 24 天
证书 iPhone Distribution  到期：2027-02-26   剩余 61 天
```

**24 天后这张描述文件就废了**，共享证书也随时可能被吊销。
长期用建议自己申请开发者账号（688 元/年）或走免费 Apple ID 自签（7 天有效）。

## 2026-12-26 升级 CodeDirectory v0x20400（execSeg）

- 现象：OTA 能装出桌面图标（云下载占位），但打开弹「“CarWithin”需要更新——此 App 的开发者需要更新 App 以在此 iOS 版本上正常工作」。
- 判定：非证书不信任（否则是「无法验证 App」）。可能原因：①旧安装残留占位；②CD 版本 0x20200 缺 execSegBase/Limit/Flags，新 iOS 判为不兼容。
- 改动：sign_ipa.py build_codedirectory 默认 version=0x20400，写入 __TEXT 的 vmaddr/vmsize，主二进制 execFlags=0x1(CS_EXECSEG_MAIN_BINARY)，appex=0；codeLimit64 回填真实 code_limit（原为0）。
- 重签验证 11 项全过（CD v0x20400, 3922 槽, 5 特殊槽, 页哈希/CodeResources/CMS 验签通过）。
- 新包：build/CarWithin-signed.ipa (7,381,151B)，云端 https://aka.doubaocdn.com/s/SXGmNOPDgt
- 新 manifest：https://aka.doubaocdn.com/s/fm6HxLbWED
- 待真机复测：先删除旧占位再 OTA；若仍「需要更新」，转查 App 自身 SDK/最低系统/架构，并改用爱思 Windows 安装引擎交叉验证。

## 2026-12-26 第二轮：对齐金标准，修掉 3 个签名结构错误

真机仍弹「需要更新」后，用 compare_slots.py / check_ent_hash.py 对全能签金标准做字节级反证，发现：

1. **execSegBase 必须为 0**（zsign signing.cpp:492 固定写 0）。此前误填 __TEXT 真实 vmaddr=0x100000000；execSegLimit 用 __TEXT vmsize 是对的。
2. **CD slot-5(XML Entitlements) 哈希对象是「含 8 字节 CS blob 头的完整 slot」，不是裸 XML**。金标准 sha256(整blob)=0aca3c0e…，sha256(去头)=615bb464…；旧签名器错用裸 XML。我们的 XML 裸内容与金标准逐字节相同（580B），只是哈希对象错。
3. **缺 DER entitlements（slot7, magic 0xfade7172）**。Apple 格式：外层 SET(0x31)，每个 key/value 为 SEQUENCE(0x30)，key=UTF8(0x0c)，bool=01、string=0c、array=30；DER body 231B、整 blob 239B（与金标准同尺寸）。注意 DER SET 物理顺序金标准也非字典序，iOS 按 key 解析、不校验顺序；zsign 旧源码的 0x70/0xb0 外层与真实 Apple(0x31) 不同，未采用。
   - 有 DER 时 nSpecialSlots=7（-1 Info/-2 Req/-3 Res/-4 空/-5 XML Ent/-6 空/-7 DER Ent），SuperBlob 顺序 CD→Req→XML Ent→DER Ent→CMS。

改动文件：sign_ipa.py（execBase=0、新增 _der_* / build_der_entitlements_blob、slot5 改整 blob、加 slot7 与 SuperBlob 项）；verify_signed.py（slot5 整 blob、新增 slot7 校验、修临时变量覆盖 CD dict）；新增 tools/der_entitlements.py、compare_slots.py、check_ent_hash.py。

结果：主/扩展两个 Mach-O 均 v0x20400、nsp=7、execBase=0；verify 12 项全过（含 slot5/slot7 MATCH、CMS 公钥验签）。
新包 build/CarWithin-signed.ipa (7,381,372B)：https://aka.doubaocdn.com/s/FjzTgpDdZv
manifest：https://aka.doubaocdn.com/s/ijkC6hzTa8
二维码：https://aka.doubaocdn.com/s/kH8Ht9Vtkn

待真机复测。若仍「需要更新」，签名结构已与可运行的金标准等价，转向：①确认手机 iOS 版本（疑似 App minOS16/旧SDK 兼容或 OTA 下载占位）；②爱思 USB 安装取真实错误码（ApplicationVerificationFailed / code signature version 等）；③换一个确认兼容的简单 IPA 交叉验证。

## 2026-12-26 第三轮：对「全能签签好的同一 App」做二进制级对照，修掉 6 处差异（✅ 真机安装成功）

飞哥用全能签对同一份 CarWithin 加同一张证书签名成功，导出成功包（`CarWithin_1.2.2_20261226_114055.ipa`，7,369,953B）做金标准。逐文件/逐槽位对照后发现（均为我方 bug）：

1. **appex 的 CodeDirectory identifier 写错了**：我方把主 App bundle id 套给了 appex（CD 短 17 字节，ident=com.hanlinzhou.SameDeviceCarPlayPoC）；金标准是 appex 自己的 `…PoC.ProjectionWidget`。改为每个 bundle 读自己的 Info.plist（identifier + slot-1 Info.plist 哈希都用 appex 自己的）。
2. **appex 缺 embedded.mobileprovision**：金标准 `PlugIns/ProjectionWidget.appex/embedded.mobileprovision` 有 12175B，我方漏放 → iOS 校验嵌套代码签名直接判 appex 无效。改为给每个 .appex/.xpc 都放一份。
3. **CodeResources 封存口径**：金标准（zsign/全能签口径）封存「除本 bundle 主可执行文件和本 bundle 自己的 _CodeSignature/ 外的全部文件」——连嵌套 appex 的二进制、appex 的 _CodeSignature/CodeResources 都作为普通文件封存；rules/rules2 是 5 项/10 项的简化集，files2 条目格式 `{hash, hash2(, optional)}`，.lproj 下带 optional，Info.plist/PkgInfo 只进 files 不进 files2。我方原版跳过所有 Mach-O、rules2 为空 → 规则 "^.*" 命中但没封存，iOS 会判「未封存内容」。已按金标准重写 build_coderesources，并改成**逐层封存+签名（内层 appex 先签，外层再封存已签好的内层字节）**。
4. **appex 的 execSegFlags** 应为 1（zsign 对 appex 也写 CS_EXECSEG_MAIN_BINARY）→ 改为 MH_EXECUTE 一律 1。
5. **codeLimit64** 金标准为 0（codeLimit 在 32 位内时不用）→ 改为写 0。
6. **Requirements / DER 顺序**：对齐 zsign `SlotBuildRequirements` 逐字节格式（identifier + anchor apple generic + certificate leaf[subject.CN]="iPhone Distribution: Yonsei Medical Center" + certificate 1[field.1.2.840.113635.100.6.2.1] exists，196B/212B 与金标准完全一致）；DER entitlements 不再按编码字节排序，保持 plist 原序（与金标准逐字节相同）。

对照结论（`tools/compare_golden.py` 回归脚本 48 项全过）：新包与全能签成功包的 **Requirements、XML/DER entitlements、CodeDirectory 头 88B、CD 长度(125863/1560)、ident、team、nSpecialSlots、nCodeSlots、execSeg(0, limit, 1)、CodeResources 规则与封存文件清单、zip 文件清单** 全部一致；唯一保留差异是金标准改了 Info.plist（MinimumOSVersion 16→10、删 UIRequiredDeviceCapabilities、加 UIFileSharingEnabled/UISupportsDocumentBrowser），那是全能签的「解除系统版本限制」签名选项，我方不跟。

verify_signed.py 12 项全过。新包 build/CarWithin-signed.ipa（7,389,243B）：
- IPA：https://aka.doubaocdn.com/s/7dOBV0Of3f
- manifest：https://aka.doubaocdn.com/s/EZIuPZT6sC
- 二维码：https://aka.doubaocdn.com/s/0NV3Rctuaq

**真机结果：飞哥通过 OTA 安装成功，可进界面。** 至此纯 Python Windows 端重签名链路闭环。
