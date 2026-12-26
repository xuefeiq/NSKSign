#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
解剖 IPA 的签名结构。

用途：不依赖任何签名工具，直接看一个"能装机"的 IPA 里签名到底长什么样，
     作为我们 SignEngine 的验收标准（黄金参照）。

用法：
    python inspect_ipa_signature.py <a.ipa> [b.ipa ...] -o report.md
"""

import os
import sys
import zipfile
import plistlib
import struct
import hashlib
import json
import datetime
import argparse

# ---------- Mach-O 常量 ----------
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_CODE_SIGNATURE = 0x1D
LC_ENCRYPTION_INFO = 0x21
LC_ENCRYPTION_INFO_64 = 0x2C

# ---------- CodeSigning blob 常量 ----------
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171
CSMAGIC_REQUIREMENT = 0xFADE0C00
CSMAGIC_REQUIREMENTS = 0xFADE0C01
CSMAGIC_BLOBWRAPPER = 0xFADE0B01   # CMS 签名本体

SLOT_NAMES = {
    0x00000000: "CodeDirectory",
    0x00000001: "Info.plist 哈希槽",
    0x00000002: "Requirements",
    0x00000003: "ResourceDir 哈希槽",
    0x00000004: "Application 哈希槽",
    0x00000005: "Entitlements(XML)",
    0x00000007: "Entitlements(DER)",
    0x00010000: "CMS 签名(PKCS#7)",
}
for _i in range(0x1000, 0x1006):
    SLOT_NAMES[_i] = "AlternateCodeDirectory"

HASH_NAMES = {1: "SHA1", 2: "SHA256", 3: "SHA256-truncated", 4: "SHA384", 5: "SHA512"}


# ============================================================
# Mach-O
# ============================================================

def parse_fat(data):
    """如果是 fat，返回 [(cputype, offset, size)]，否则返回 None"""
    if len(data) < 8:
        return None
    magic = struct.unpack(">I", data[:4])[0]
    if magic == FAT_MAGIC:
        n = struct.unpack(">I", data[4:8])[0]
        archs = []
        for i in range(n):
            off = 8 + i * 20
            cputype, cpusub, offset, size, align = struct.unpack(">iIIII", data[off:off + 20])
            archs.append((cputype, offset, size))
        return archs
    if magic == FAT_MAGIC_64:
        n = struct.unpack(">I", data[4:8])[0]
        archs = []
        for i in range(n):
            off = 8 + i * 32
            cputype, cpusub, offset, size = struct.unpack(">iIQQ", data[off:off + 24])
            archs.append((cputype, offset, size))
        return archs
    return None


def parse_thin(data, base=0):
    """解析一个 thin Mach-O 的头部与关键 load command"""
    info = {}
    magic = struct.unpack("<I", data[base:base + 4])[0]
    if magic != MH_MAGIC_64:
        info["error"] = "非 64-bit little-endian Mach-O (magic=0x%08x)" % magic
        return info

    (cputype, cpusubtype, filetype, ncmds, sizeofcmds,
     flags, reserved) = struct.unpack("<iIIIIII", data[base + 4:base + 32])

    cpu_names = {12: "arm", 0x0100000C: "arm64", 7: "x86", 0x01000007: "x86_64"}
    info["cputype"] = cpu_names.get(cputype, hex(cputype))
    info["ncmds"] = ncmds
    info["flags"] = hex(flags)

    p = base + 32
    sig = None
    crypt = None
    for _ in range(ncmds):
        if p + 8 > len(data):
            break
        cmd, cmdsize = struct.unpack("<II", data[p:p + 8])
        if cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack("<II", data[p + 8:p + 16])
            sig = (base + dataoff, datasize)
        elif cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64):
            cryptoff, cryptsize, cryptid = struct.unpack("<III", data[p + 8:p + 20])
            crypt = {"cryptid": cryptid, "cryptsize": cryptsize}
        p += cmdsize

    info["code_signature"] = sig
    info["encryption"] = crypt
    return info


# ============================================================
# CodeSigning SuperBlob
# ============================================================

def parse_superblob(data, offset, size):
    """解析 LC_CODE_SIGNATURE 指向的 SuperBlob，返回 slots 字典"""
    result = {"blobs": [], "raw_size": size}
    magic, length, count = struct.unpack(">III", data[offset:offset + 12])
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        result["error"] = "SuperBlob magic 0x%08x 不符" % magic
        return result

    result["magic"] = "0x%08x" % magic
    result["count"] = count

    for i in range(count):
        p = offset + 12 + i * 8
        btype, boff = struct.unpack(">II", data[p:p + 8])
        abs_off = offset + boff
        if abs_off + 8 > len(data):
            continue
        bmagic, blen = struct.unpack(">II", data[abs_off:abs_off + 8])
        blob = {
            "slot_type": "0x%08x" % btype,
            "slot_name": SLOT_NAMES.get(btype, "?"),
            "blob_magic": "0x%08x" % bmagic,
            "blob_size": blen,
        }

        if bmagic == CSMAGIC_CODEDIRECTORY:
            blob.update(parse_codedirectory(data, abs_off, blen))
        elif bmagic == CSMAGIC_EMBEDDED_ENTITLEMENTS:
            ent_raw = data[abs_off + 8:abs_off + blen]
            try:
                blob["entitlements"] = plistlib.loads(ent_raw)
            except Exception as e:
                blob["entitlements_error"] = str(e)
        elif bmagic == 0xFADE7172:
            blob["note"] = "DER 编码的 entitlements（iOS 15+ 常见），体积 %d 字节" % blen
        elif bmagic == CSMAGIC_BLOBWRAPPER:
            blob["note"] = "CMS 签名本体（PKCS#7）"

        result["blobs"].append(blob)

    return result


def parse_codedirectory(data, off, length):
    """CodeDirectory 结构（0xfade0c02）"""
    cd = {}
    (magic, length2, version, flags, hashOffset, identOffset,
     nSpecialSlots, nCodeSlots, codeLimit, hashSize, hashType,
     platform, pageSize, spare2) = struct.unpack(">IIIIIIIIIBBBBI",
                                                 data[off:off + 44])
    cd["version"] = "0x%x" % version
    cd["flags"] = "0x%x" % flags
    cd["nCodeSlots"] = nCodeSlots
    cd["nSpecialSlots"] = nSpecialSlots
    cd["codeLimit"] = codeLimit
    cd["hashType"] = HASH_NAMES.get(hashType, str(hashType))
    cd["pageSize"] = (1 << pageSize) if pageSize else 0

    # identifier (以 \0 结尾的字符串)
    end = data.find(b"\x00", off + identOffset)
    cd["identifier"] = data[off + identOffset:end].decode("utf-8", "replace")

    # teamID：version >= 0x20200
    # 布局：header(44) + scatterOffset(4) = 48 起才是 teamOffset
    if version >= 0x20200:
        (teamOffset,) = struct.unpack(">I", data[off + 48:off + 52])
        if teamOffset:
            e = data.find(b"\x00", off + teamOffset)
            cd["teamID"] = data[off + teamOffset:e].decode("utf-8", "replace")
        else:
            cd["teamID"] = ""

    # cdhash：对整个 CodeDirectory blob 做 hash，取前 20 字节
    algo = {1: "sha1", 2: "sha256", 3: "sha256", 4: "sha384", 5: "sha512"}.get(hashType, "sha256")
    h = hashlib.new(algo, data[off:off + length]).digest()
    cd["cdhash"] = h[:20].hex()

    # 哈希表大小校验：hashSize 覆盖代码是否有缺页
    cd["codeSlotsHashBytes"] = nCodeSlots * hashSize

    return cd


# ============================================================
# mobileprovision
# ============================================================

def extract_provision_plist(raw):
    """从 CMS 里抠出 plist（先试 XML，再试 binary）"""
    start = raw.find(b"<?xml")
    if start >= 0:
        end = raw.find(b"</plist>", start)
        if end > 0:
            try:
                return plistlib.loads(raw[start:end + 8])
            except Exception:
                pass
    # binary plist: 找 bplist00
    b = raw.find(b"bplist00")
    if b >= 0:
        try:
            return plistlib.loads(raw[b:])
        except Exception:
            pass
    return None


# ============================================================
# 主流程
# ============================================================

def analyse(ipa_path):
    r = {"ipa": os.path.basename(ipa_path), "size_mb": round(os.path.getsize(ipa_path) / 1048576, 2)}
    z = zipfile.ZipFile(ipa_path)
    names = z.namelist()

    # 顶层 app
    apps = sorted({n.split("/")[1] for n in names
                   if n.startswith("Payload/") and n.split("/")[1].endswith(".app")})
    if not apps:
        r["error"] = "Payload 下没有 .app"
        return r
    app = apps[0]
    pref = "Payload/%s/" % app
    r["app_bundle"] = app

    # 是否有 _CodeSignature
    sig_files = [n for n in names if n.startswith(pref + "_CodeSignature/")]
    r["has_code_signature_dir"] = bool(sig_files)
    r["code_signature_files"] = sig_files[:10]

    # Info.plist
    try:
        info = plistlib.loads(z.read(pref + "Info.plist"))
        r["bundle_id"] = info.get("CFBundleIdentifier")
        r["executable"] = info.get("CFBundleExecutable")
        r["version"] = info.get("CFBundleShortVersionString")
        r["min_os"] = info.get("MinimumOSVersion")
    except Exception as e:
        r["info_plist_error"] = str(e)

    # embedded.mobileprovision
    prov_path = pref + "embedded.mobileprovision"
    if prov_path in names:
        raw = z.read(prov_path)
        r["provision_size"] = len(raw)
        p = extract_provision_plist(raw)
        if p:
            prov = {
                "Name": p.get("Name"),
                "TeamIdentifier": p.get("TeamIdentifier"),
                "TeamName": p.get("TeamName"),
                "AppIDName": p.get("AppIDName"),
                "ExpirationDate": str(p.get("ExpirationDate")),
                "ProvisionsAllDevices": p.get("ProvisionsAllDevices"),
                "ProvisionedDevices_count": len(p.get("ProvisionedDevices") or []),
                "DeveloperCertificates_count": len(p.get("DeveloperCertificates") or []),
                "Entitlements": p.get("Entitlements"),
            }
            r["provision"] = prov
        else:
            r["provision_parse"] = "解不出 plist"
    else:
        r["provision"] = None

    # CodeResources
    cr_path = pref + "_CodeSignature/CodeResources"
    if cr_path in names:
        try:
            cr = plistlib.loads(z.read(cr_path))
            rules = cr.get("rules", {})
            files = cr.get("files", {})
            files2 = cr.get("files2", {})
            r["code_resources"] = {
                "rules_count": len(rules),
                "files_count": len(files),
                "files2_count": len(files2),
                "rule_keys": sorted(rules.keys())[:12],
                "sample_files2": sorted(list(files2.keys()))[:5],
                "has_cdhash": "cdhash" in json.dumps(cr),
            }
        except Exception as e:
            r["code_resources_error"] = str(e)

    # 主二进制
    exe = r.get("executable")
    if exe:
        exe_path = pref + exe
        if exe_path in names:
            data = z.read(exe_path)
            r["exec_size_mb"] = round(len(data) / 1048576, 2)
            archs = parse_fat(data)
            if archs:
                r["fat"] = [{"cputype": hex(a[0]), "offset": a[1], "size": a[2]} for a in archs]
                # 取 arm64 (0x0100000C)
                target = next((a for a in archs if a[0] == 0x0100000C), archs[0])
                m = parse_thin(data, target[1])
            else:
                m = parse_thin(data, 0)

            sig = m.get("code_signature")
            m["code_signature"] = {"offset": sig[0], "size": sig[1]} if sig else None

            if sig:
                m["signature_blob"] = parse_superblob(data, sig[0], sig[1])
            r["macho"] = m

    # 嵌套：Frameworks / PlugIns 的签名覆盖情况
    nested = {}
    for n in names:
        for marker in (".framework/_CodeSignature/", ".appex/_CodeSignature/"):
            if marker in n:
                key = n.split(marker)[0]
                nested[key] = True
    r["nested_signed"] = sorted(nested.keys())
    r["nested_count"] = len(nested)

    # Frameworks 目录是否存在
    r["has_frameworks_dir"] = any(n.startswith(pref + "Frameworks/") for n in names)

    return r


def to_markdown(results):
    lines = []
    lines.append("# IPA 签名结构解剖报告\n")
    lines.append("生成时间：%s\n" % datetime.datetime.now().strftime("%Y-%m-%d %H:%M"))
    lines.append("样本数：%d\n" % len(results))

    for r in results:
        lines.append("\n---\n")
        lines.append("## %s  (%.2f MB)\n" % (r["ipa"], r["size_mb"]))
        if "error" in r:
            lines.append("**错误**：%s\n" % r["error"])
            continue

        lines.append("| 项 | 值 |")
        lines.append("|---|---|")
        lines.append("| 主 bundle | `%s` |" % r.get("app_bundle"))
        lines.append("| Bundle ID | `%s` |" % r.get("bundle_id"))
        lines.append("| 可执行文件 | `%s` （%.2f MB） |" % (r.get("executable"), r.get("exec_size_mb", 0)))
        lines.append("| 版本 / 最低系统 | %s / %s |" % (r.get("version"), r.get("min_os")))
        lines.append("| 有 _CodeSignature 目录 | %s |" % r.get("has_code_signature_dir"))
        lines.append("| 有 embedded.mobileprovision | %s |" % (r.get("provision") is not None))
        lines.append("| 有 Frameworks 目录 | %s |" % r.get("has_frameworks_dir"))
        lines.append("| 嵌套已签名项 | %d 个 |" % r.get("nested_count", 0))

        prov = r.get("provision")
        if prov:
            lines.append("\n### 描述文件\n")
            lines.append("| 项 | 值 |")
            lines.append("|---|---|")
            lines.append("| 名称 | %s |" % prov.get("Name"))
            lines.append("| TeamID | `%s` |" % prov.get("TeamIdentifier"))
            lines.append("| TeamName | %s |" % prov.get("TeamName"))
            lines.append("| AppIDName | %s |" % prov.get("AppIDName"))
            lines.append("| 到期 | %s |" % prov.get("ExpirationDate"))
            lines.append("| ProvisionsAllDevices | %s |" % prov.get("ProvisionsAllDevices"))
            lines.append("| 设备数 | %s |" % prov.get("ProvisionedDevices_count"))
            lines.append("| 证书数 | %s |" % prov.get("DeveloperCertificates_count"))

            ents = prov.get("Entitlements") or {}
            if ents:
                lines.append("\n**描述文件 Entitlements（%d 个 key）**\n" % len(ents))
                lines.append("```xml")
                try:
                    lines.append(plistlib.dumps(ents).decode("utf-8", "replace"))
                except Exception:
                    lines.append(json.dumps(ents, default=str, ensure_ascii=False, indent=2))
                lines.append("```")

        cr = r.get("code_resources")
        if cr:
            lines.append("\n### CodeResources\n")
            lines.append("- 规则数：%d" % cr["rules_count"])
            lines.append("- files 条目：%d" % cr["files_count"])
            lines.append("- files2 条目：%d" % cr["files2_count"])
            lines.append("- 是否含 cdhash：%s" % cr["has_cdhash"])
            lines.append("- 规则键：`%s`" % "`, `".join(cr["rule_keys"]))

        m = r.get("macho")
        if m:
            lines.append("\n### 主二进制签名\n")
            lines.append("| 项 | 值 |")
            lines.append("|---|---|")
            lines.append("| 架构 | %s |" % m.get("cputype"))
            if m.get("fat"):
                lines.append("| fat 含架构数 | %d |" % len(m["fat"]))
            lines.append("| 加密 (cryptid) | %s |" % (m.get("encryption") or {}).get("cryptid", "无 LC_ENCRYPTION_INFO"))
            cs = m.get("code_signature")
            lines.append("| LC_CODE_SIGNATURE | %s |" % ("offset %d, %d 字节" % (cs["offset"], cs["size"]) if cs else "**不存在（未签名）**"))

            sb = m.get("signature_blob")
            if sb:
                lines.append("| SuperBlob | %s，%d 个 slot |" % (sb.get("magic", ""), sb.get("count", 0)))
                lines.append("\n**签名 slot 明细**\n")
                lines.append("| slot | 类型 | blob | 大小 |")
                lines.append("|---|---|---|---|")
                for b in sb.get("blobs", []):
                    lines.append("| %s | %s | %s | %d |" % (
                        b["slot_name"], b["slot_type"], b.get("blob_magic", ""), b.get("blob_size", 0)))

                for b in sb.get("blobs", []):
                    if b.get("slot_name") == "CodeDirectory":
                        lines.append("\n**CodeDirectory**\n")
                        lines.append("| 项 | 值 |")
                        lines.append("|---|---|")
                        lines.append("| version | %s |" % b.get("version"))
                        lines.append("| identifier | `%s` |" % b.get("identifier"))
                        lines.append("| **teamID** | `%s` |" % b.get("teamID", "（无）"))
                        lines.append("| hashType | %s |" % b.get("hashType"))
                        lines.append("| pageSize | %d |" % b.get("pageSize", 0))
                        lines.append("| nCodeSlots | %d |" % b.get("nCodeSlots", 0))
                        lines.append("| nSpecialSlots | %d |" % b.get("nSpecialSlots", 0))
                        lines.append("| **cdhash** | `%s` |" % b.get("cdhash"))
                    if b.get("slot_type") == "0x00000005" and b.get("entitlements"):
                        lines.append("\n**签名内嵌 Entitlements（真正生效的那份）**\n")
                        lines.append("```xml")
                        try:
                            lines.append(plistlib.dumps(b["entitlements"]).decode("utf-8", "replace"))
                        except Exception:
                            lines.append(str(b["entitlements"]))
                        lines.append("```")

    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ipas", nargs="+")
    ap.add_argument("-o", "--out", default="report.md")
    ap.add_argument("-j", "--json", default=None)
    args = ap.parse_args()

    results = []
    for p in args.ipas:
        print("分析 %s ..." % os.path.basename(p))
        try:
            results.append(analyse(p))
        except Exception as e:
            results.append({"ipa": os.path.basename(p), "size_mb": 0, "error": repr(e)})

    md = to_markdown(results)
    with open(args.out, "w", encoding="utf-8") as f:
        f.write(md)
    print("报告已写入 %s" % args.out)

    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(results, f, ensure_ascii=False, indent=2, default=str)
        print("JSON 已写入 %s" % args.json)


if __name__ == "__main__":
    main()
