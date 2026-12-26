# tools/ — Windows 端纯 Python iOS 重签名工具链

不依赖 Mac / Xcode / zsign，用 `cryptography` + `asn1crypto` 完成 IPA 重签名，
逻辑对标 zsign，产物已与「全能签」成功包做过逐字节回归（真机安装通过）。

## 环境

```powershell
py -3 -m pip install cryptography asn1crypto qrcode[pil]
```

Python 3.13 / Windows 11 验证通过。

## 流程

```powershell
# 1) 签名（企业证书 / 描述文件）
python tools\sign_ipa.py --ipa in.ipa --p12 cert.p12 --password <p12密码> `
    --profile cert.mobileprovision --out out.ipa --work build\work

# 2) 密码学自验（页面哈希 / 特殊槽 / CodeResources / CMS 验签，12 项）
python tools\verify_signed.py --ipa out.ipa --profile cert.mobileprovision

# 3) 结构不变量回归；带 --golden 则与已成功安装的包逐项对照
python tools\compare_golden.py --ipa out.ipa
python tools\compare_golden.py --ipa out.ipa --golden golden.ipa

# 4) 解剖任意 IPA 的签名结构（生成 markdown / json 报告）
python tools\inspect_ipa_signature.py a.ipa b.ipa -o report.md -j report.json
```

## 文件

| 文件 | 作用 |
|---|---|
| `sign_ipa.py` | 核心签名器：逐层封存 + 签名（内层 appex 先签，外层再封存已签字节） |
| `inspect_ipa_signature.py` | IPA / Mach-O / CodeSigning SuperBlob 解剖，`sign_ipa.py` 依赖它的 `extract_provision_plist` |
| `verify_signed.py` | 真实验签：重算页面哈希与特殊槽、逐文件校验 CodeResources、CMS 公钥验签 |
| `compare_golden.py` | 回归脚本：校验不变量；带 `--golden` 对照金标准包的逐字节差异 |
| `der_entitlements.py` / `compare_slots.py` / `check_ent_hash.py` | 调试辅助（DER 编码、槽位对比、entitlements 哈希核对） |
| `ota_server.py` / `make_ota_manifest.py` / `make_qr.py` | 生成 OTA `manifest.plist`、二维码、本地分发服务 |

## 签名器已对齐的关键点（对金标准逐字节核过）

- appex / xpc：用自己的 `CFBundleIdentifier` 做 CodeDirectory identifier、用自己 Info.plist 算 slot -1，且每个嵌套 bundle 都放 `embedded.mobileprovision`
- 逐层封存：内层先签，外层 CodeResources 封存内层已签字节；封存范围 = 本 bundle 内「除主可执行文件和自身 `_CodeSignature/`」的全部文件；Info.plist/PkgInfo 只进 `files` 不进 `files2`；`.lproj/` 带 `optional`
- CodeDirectory v0x20400：`execSegBase=0`、`execSegLimit=__TEXT.vmsize`、MH_EXECUTE `execSegFlags=1`、`codeLimit64=0`
- Requirements 按 zsign `SlotBuildRequirements` 格式（identifier + anchor apple generic + leaf[subject.CN] + WWDR OID exists）
- DER entitlements (slot 7)：外层 SET(0x31)，条目顺序保持 plist 原序；slot 5/7 的 CD 哈希对象是含 8 字节 blob 头的完整 slot
- CMS 附 Apple WWDR 中间证书（`third_party/certchain/`）

详细验证记录见 [docs/Windows端真签名验证.md](../docs/Windows端真签名验证.md)。
