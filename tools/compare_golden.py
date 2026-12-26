#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
回归对照脚本：校验签名产物是否满足「全能签成功包」口径；带 --golden 时逐项对比金标准。

用法:
  python compare_golden.py --ipa build/CarWithin-signed.ipa
  python compare_golden.py --ipa build/CarWithin-signed.ipa --golden 全能签成功包.ipa

不带 --golden：只跑结构不变量检查
  - 每个嵌套 bundle（appex）有自己的 embedded.mobileprovision
  - appex 的 CodeDirectory identifier == 它自己 Info.plist 的 CFBundleIdentifier（不能用主 App 的）
  - CD 特殊槽 -1/-3 分别等于 本 bundle Info.plist / CodeResources 的 sha256
  - CodeResources 规则集 = zsign/全能签口径；封存本 bundle 内「除主可执行文件和自身 _CodeSignature/
    外的全部文件」（含嵌套 appex 的二进制与其 CodeResources）；files2 逐文件哈希与包内实际字节一致
  - Requirements 是 zsign SlotBuildRequirements 格式（identifier + subject.CN + WWDR OID）
  - DER entitlements 条目顺序 == XML entitlements 的 key 顺序
  - CodeDirectory v0x20400、nSpecialSlots=7、codeLimit64=0、MH_EXECUTE 的 execSegFlags=1

带 --golden：额外逐项对比金标准
  - Requirements / XML entitlements / DER entitlements 逐字节相等
  - CodeDirectory 头 88B、长度、ident、team 相等
  - CodeResources 的 rules/rules2 相等、files/files2 键集合相等
  - zip 文件清单相等
"""

import argparse
import hashlib
import plistlib
import struct
import sys
import zipfile

PASS = "✅"
FAIL = "❌"

CSMAGIC_REQUIREMENTS = 0xFADE0C01
WWDR_OID = bytes.fromhex("2a864886f76364060201")

EXPECTED_RULES = {
    "^.*", "^.*\\.lproj/", "^.*\\.lproj/locversion.plist$", "^Base\\.lproj/", "^version.plist$",
}
EXPECTED_RULES2 = {
    ".*\\.dSYM($|/)", "^(.*/)?\\.DS_Store$", "^.*", "^.*\\.lproj/",
    "^.*\\.lproj/locversion.plist$", "^Base\\.lproj/", "^Info\\.plist$",
    "^PkgInfo$", "^embedded\\.provisionprofile$", "^version\\.plist$",
}


# ---------------- 解析工具 ----------------

def is_macho(b):
    if len(b) < 4:
        return False
    m = struct.unpack("<I", b[:4])[0]
    mb = struct.unpack(">I", b[:4])[0]
    return m == 0xFEEDFACF or mb in (0xCAFEBABE, 0xCAFEBABF)


def cs_slots(b):
    """返回 (slot dict, LC_CODE_SIGNATURE 的 datasize)"""
    ncmds = struct.unpack_from("<I", b, 16)[0]
    o = 32
    off = size = None
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", b, o)
        if cmd == 0x1D:
            off, size = struct.unpack_from("<II", b, o + 8)
            break
        o += sz
    if off is None:
        return None, 0
    sb = b[off:off + size]
    _, _, cnt = struct.unpack_from(">III", sb, 0)
    slots = {}
    for i in range(cnt):
        t, oo = struct.unpack_from(">II", sb, 12 + i * 8)
        m, l = struct.unpack_from(">II", sb, oo)
        slots[t] = sb[oo:oo + l]
    return slots, size


def parse_cd(cd):
    (magic, length, ver, flags, hash_off, ident_off, n_special, n_code,
     code_limit) = struct.unpack_from(">IIIIIIIII", cd, 0)
    hash_size, hash_type, platform, page_size = struct.unpack_from(">BBBB", cd, 36)
    scatter = struct.unpack_from(">I", cd, 44)[0] if ver >= 0x20100 else 0
    team_off = struct.unpack_from(">I", cd, 48)[0] if ver >= 0x20200 else 0
    cl64 = struct.unpack_from(">Q", cd, 56)[0] if ver >= 0x20300 else 0
    eb = el = ef = 0
    if ver >= 0x20400:
        eb, el, ef = struct.unpack_from(">QQQ", cd, 64)
    ident = cd[ident_off:cd.index(b"\x00", ident_off)].decode()
    team = cd[team_off:cd.index(b"\x00", team_off)].decode() if team_off else ""
    return dict(magic=magic, length=length, version=ver, flags=flags,
                hashOffset=hash_off, identOffset=ident_off,
                nSpecialSlots=n_special, nCodeSlots=n_code, codeLimit=code_limit,
                hashSize=hash_size, hashType=hash_type, pageSize=page_size,
                scatterOffset=scatter, teamOffset=team_off, codeLimit64=cl64,
                execBase=eb, execLimit=el, execFlags=ef, ident=ident, team=team,
                header=cd[:88])


def der_keys(der_blob):
    b = der_blob[8:]  # 去 8 字节 CS blob 头
    assert b[0] == 0x31
    def rlen(buf, i):
        if buf[i] < 0x80:
            return buf[i], i + 1
        n = buf[i] & 0x7F
        return int.from_bytes(buf[i + 1:i + 1 + n], "big"), i + 1 + n
    l, i = rlen(b, 1)
    end = i + l
    out = []
    while i < end:
        assert b[i] == 0x30
        l, i = rlen(b, i + 1)
        e = i + l
        kl, i2 = rlen(b, i + 1)
        out.append(b[i2:i2 + kl].decode())
        i = e
    return out


class Bundle:
    """zip 里的一个 bundle（主 .app 或嵌套 .appex 等）"""

    def __init__(self, z, prefix):
        self.z = z
        self.prefix = prefix.rstrip("/") + "/"
        self.members = [n for n in z.namelist()
                        if n.startswith(self.prefix) and not n.endswith("/")]
        self.info = plistlib.loads(z.read(self.prefix + "Info.plist"))

    def has(self, rel):
        return (self.prefix + rel) in self.z.namelist()

    def read(self, rel):
        return self.z.read(self.prefix + rel)

    @property
    def main_exe(self):
        return self.prefix + self.info.get("CFBundleExecutable", "")

    def own_files(self):
        """应被封存的相对路径（除主可执行文件、自身 _CodeSignature/）"""
        out = []
        for n in self.members:
            rel = n[len(self.prefix):]
            if rel.startswith("_CodeSignature/"):
                continue
            if n == self.main_exe:
                continue
            out.append(rel)
        return out

    def nested_bundles(self):
        out = []
        seen = set()
        for n in self.members:
            rel = n[len(self.prefix):]
            parts = rel.split("/")
            for i, p in enumerate(parts[:-1]):
                if p.endswith((".appex", ".app", ".framework", ".xpc")):
                    pre = self.prefix + "/".join(parts[:i + 1])
                    if pre not in seen and (pre + "/Info.plist") in self.z.namelist():
                        seen.add(pre)
                        out.append(pre)
                    break
        return out


def check_zip(ipa):
    """返回 (zipfile, names, app_prefix, bundles)"""
    z = zipfile.ZipFile(ipa)
    names = [n for n in z.namelist() if not n.endswith("/")]
    app = [n for n in names if n.endswith(".app/Info.plist")][0]
    app_prefix = app.rsplit("/", 1)[0]
    bundles = {app_prefix: Bundle(z, app_prefix)}
    for nested in bundles[app_prefix].nested_bundles():
        bundles[nested] = Bundle(z, nested)
    return z, names, app_prefix, bundles


# ---------------- 检查 ----------------

def run(ipa, golden_path=None):
    results = []

    def add(ok, msg):
        results.append((PASS if ok else FAIL, msg))

    z, names, app_prefix, bundles = check_zip(ipa)
    app = bundles[app_prefix]

    # --- 1. 每个 bundle 的嵌套要求 + 签名标识 ---
    for bname, b in bundles.items():
        if b is not app:
            add(b.has("embedded.mobileprovision"),
                f"{bname[len(app_prefix) + 1:]} 内有 embedded.mobileprovision")

    for bname, b in bundles.items():
        exe_member = b.main_exe
        if exe_member not in b.z.namelist():
            add(False, f"{bname}: 找不到主可执行文件 {exe_member}")
            continue
        data = b.z.read(exe_member)
        slots, _ = cs_slots(data)
        if not slots or 0 not in slots:
            add(False, f"{bname}: 主二进制无 CodeDirectory")
            continue
        cd = parse_cd(slots[0])
        label = bname.split("/")[-1]

        # identifier 必须是本 bundle 自己的
        add(cd["ident"] == b.info.get("CFBundleIdentifier"),
            f"{label}: CD identifier = 本 bundle CFBundleIdentifier（{cd['ident']}）")

        # 特殊槽 -1 本 bundle Info.plist、-3 本 bundle CodeResources
        ok1 = cd["hashOffset"] > 0 and b.read("Info.plist") and \
            hashlib.sha256(b.read("Info.plist")).digest() == slots[0][
                cd["hashOffset"] - 1 * cd["hashSize"]:cd["hashOffset"]]
        add(ok1, f"{label}: CD 特殊槽 -1 = 本 bundle Info.plist 的 sha256")

        cr_member = bname + "/_CodeSignature/CodeResources"
        cr_bytes = b.z.read(cr_member) if cr_member in b.z.namelist() else b""
        ok3 = bool(cr_bytes) and hashlib.sha256(cr_bytes).digest() == slots[0][
            cd["hashOffset"] - 3 * cd["hashSize"]:cd["hashOffset"] - 2 * cd["hashSize"]]
        add(ok3, f"{label}: CD 特殊槽 -3 = 本 bundle CodeResources 的 sha256")

        # CD 形态
        add(cd["version"] == 0x20400, f"{label}: CodeDirectory version=0x20400")
        add(cd["nSpecialSlots"] == 7, f"{label}: nSpecialSlots=7（含 DER entitlements）")
        add(cd["codeLimit64"] == 0, f"{label}: codeLimit64=0（codeLimit 在 32 位内）")
        exe_type = struct.unpack_from("<I", data, 12)[0]  # filetype
        want_flags = 1 if exe_type == 2 else 0
        add(cd["execFlags"] == want_flags and cd["execBase"] == 0,
            f"{label}: execSegBase=0 / execSegFlags={want_flags}")

        # -5 / -7 哈希对象是含 8 字节头的完整 slot
        if 5 in slots and 7 in slots:
            ok5 = hashlib.sha256(slots[5]).digest() == slots[0][
                cd["hashOffset"] - 5 * cd["hashSize"]:cd["hashOffset"] - 4 * cd["hashSize"]]
            ok7 = hashlib.sha256(slots[7]).digest() == slots[0][
                cd["hashOffset"] - 7 * cd["hashSize"]:cd["hashOffset"] - 6 * cd["hashSize"]]
            add(ok5, f"{label}: CD 特殊槽 -5 = 完整 XML Entitlements slot 的 sha256")
            add(ok7, f"{label}: CD 特殊槽 -7 = 完整 DER Entitlements slot 的 sha256")
            # DER 条目顺序 == XML key 顺序
            try:
                xml_order = list(plistlib.loads(slots[5][8:]).keys())
                add(der_keys(slots[7]) == xml_order,
                    f"{label}: DER entitlements 条目顺序 = XML key 顺序")
            except Exception as e:
                add(False, f"{label}: DER 解析失败 {e}")
        else:
            add(False, f"{label}: 缺 slot5/slot7")

        # Requirements = zsign 格式
        if 2 in slots:
            req = slots[2]
            ok = (len(req) >= 20 and struct.unpack_from(">I", req, 0)[0] == CSMAGIC_REQUIREMENTS
                  and cd["ident"].encode() in req and b"subject.CN" in req and WWDR_OID in req)
            add(ok, f"{label}: Requirements 为 zsign 格式（identifier + subject.CN + WWDR OID，{len(req)}B）")
        else:
            add(False, f"{label}: 缺 Requirements slot")

        # --- CodeResources 封存完整性 ---
        if cr_bytes:
            cr = plistlib.loads(cr_bytes)
            add(set(cr["rules"].keys()) == EXPECTED_RULES,
                f"{label}: CodeResources rules 与全能签口径一致（{len(cr['rules'])} 条）")
            add(set(cr.get("rules2", {}).keys()) == EXPECTED_RULES2,
                f"{label}: CodeResources rules2 与全能签口径一致（{len(cr.get('rules2', {}))} 条）")
            want_files = set(b.own_files())
            add(set(cr["files"].keys()) == want_files,
                f"{label}: CodeResources 封存范围 = 除主可执行文件和自身 _CodeSignature/ 外全部文件（{len(want_files)} 个）")
            want_files2 = want_files - {"Info.plist", "PkgInfo"}
            add(set(cr.get("files2", {}).keys()) == want_files2,
                f"{label}: files2 键集合 = files 去掉 Info.plist/PkgInfo（{len(want_files2)} 个）")
            # 逐个哈希核对实际字节
            mism = []
            for k, v in cr.get("files2", {}).items():
                h2 = v.get("hash2") if isinstance(v, dict) else None
                if h2 and hashlib.sha256(b.z.read(bname + "/" + k)).digest() != h2:
                    mism.append(k)
            add(not mism, f"{label}: CodeResources files2 逐文件哈希与包内字节一致（不匹配 {len(mism)}）")

    # --- 2. 与金标准逐项对照 ---
    if golden_path:
        gz, gnames, gapp_prefix, gbundles = check_zip(golden_path)
        add(set(names) == set(gnames),
            f"zip 文件清单与金标准一致（我方 {len(names)} / 金标准 {len(gnames)}）")
        gapp = gbundles[gapp_prefix]
        for bname, b in bundles.items():
            rel = bname[len(app_prefix):]
            gname = None
            for cand in gbundles:
                if cand[len(gapp_prefix):] == rel:
                    gname = cand
            if gname is None:
                add(False, f"金标准缺对应 bundle {rel or '.app'}")
                continue
            gb = gbundles[gname]
            label = bname.split("/")[-1]
            slots, _ = cs_slots(b.z.read(b.main_exe))
            gslots, _ = cs_slots(gb.z.read(gb.main_exe))
            cd, gcd = parse_cd(slots[0]), parse_cd(gslots[0])
            fields = ["version", "flags", "hashType", "hashSize", "pageSize", "nSpecialSlots",
                      "nCodeSlots", "codeLimit", "codeLimit64", "execBase", "execLimit",
                      "execFlags", "ident", "team", "length"]
            diffs = [k for k in fields if cd[k] != gcd[k]]
            add(not diffs, f"{label}: CodeDirectory 字段与金标准一致" + (f"（差异 {diffs}）" if diffs else ""))
            add(cd["header"] == gcd["header"], f"{label}: CodeDirectory 头 88B 与金标准逐字节一致")
            add(slots.get(2) == gslots.get(2), f"{label}: Requirements 与金标准逐字节一致")
            add(slots.get(5) == gslots.get(5), f"{label}: XML entitlements 与金标准逐字节一致")
            add(slots.get(7) == gslots.get(7), f"{label}: DER entitlements 与金标准逐字节一致")
            cr = plistlib.loads(b.z.read(bname + "/_CodeSignature/CodeResources"))
            gcr = plistlib.loads(gb.z.read(gname + "/_CodeSignature/CodeResources"))
            add(cr["rules"] == gcr["rules"] and cr.get("rules2") == gcr.get("rules2"),
                f"{label}: CodeResources rules/rules2 与金标准一致")
            add(set(cr["files"].keys()) == set(gcr["files"].keys())
                and set(cr.get("files2", {}).keys()) == set(gcr.get("files2", {}).keys()),
                f"{label}: CodeResources 封存文件键集合与金标准一致")

    # --- 输出 ---
    print("=" * 60)
    print(f"对照报告：{ipa}" + (f"  vs  {golden_path}" if golden_path else ""))
    print("=" * 60)
    passed = 0
    for tag, msg in results:
        print(f"{tag} {msg}")
        passed += tag == PASS
    print("=" * 60)
    print(f"通过 {passed} 项，失败 {len(results) - passed} 项")
    return len(results) - passed


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--golden", default=None)
    args = ap.parse_args()
    sys.exit(1 if run(args.ipa, args.golden) else 0)
