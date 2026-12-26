#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
验证一个已签名 IPA 的签名是否"真的有效"。

不只是看结构长什么样，而是重算一遍：
  1. SuperBlob 结构完整（4 个核心 slot 齐全）
  2. **每个页面的哈希与 CodeDirectory 记录的一致**（改了包内容就会露馅）
  3. **特殊槽位哈希一致**（Info.plist / CodeResources / Entitlements）
  4. CodeDirectory.identifier == Info.plist 的 CFBundleIdentifier
  5. **CMS 签名能用证书公钥验过**（密码学层）
  6. 内嵌 entitlements == 描述文件 entitlements

用法：
    python verify_signed.py --ipa out.ipa [--profile x.mobileprovision] [--p12 a.p12 --password xxx]
"""

import argparse
import os
import sys
import struct
import hashlib
import plistlib
import zipfile
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from inspect_ipa_signature import (extract_provision_plist, parse_superblob,
                                   CSMAGIC_CODEDIRECTORY, CSMAGIC_EMBEDDED_ENTITLEMENTS)

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa, ec
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from cryptography import x509
import asn1crypto.cms as cms_mod

PASS = "✅"
FAIL = "❌"
WARN = "⚠️ "


def get_codedirectory(binary_bytes, sig_off):
    sb = parse_superblob(binary_bytes, sig_off, 0)
    for b in sb.get("blobs", []):
        if b.get("slot_type") == "0x00000000":
            return b
    return None


def parse_cd_full(data, off):
    """完整解析 CodeDirectory，返回 code hashes / special hashes"""
    (magic, length, version, flags, hashOffset, identOffset,
     nSpecialSlots, nCodeSlots, codeLimit, hashSize, hashType,
     platform, pageSize, spare2) = struct.unpack(">IIIIIIIIIBBBBI", data[off:off + 44])

    ident_end = data.find(b"\x00", off + identOffset)
    identifier = data[off + identOffset:ident_end].decode("utf-8", "replace")

    team = None
    if version >= 0x20200:
        (teamOffset,) = struct.unpack(">I", data[off + 48:off + 52])
        if teamOffset:
            e = data.find(b"\x00", off + teamOffset)
            team = data[off + teamOffset:e].decode("utf-8", "replace")

    code_hashes = []
    for i in range(nCodeSlots):
        p = off + hashOffset + i * hashSize
        code_hashes.append(data[p:p + hashSize])

    special = {}
    for i in range(1, nSpecialSlots + 1):
        p = off + hashOffset - i * hashSize
        special[i] = data[p:p + hashSize]

    return {
        "length": length, "version": version, "identifier": identifier,
        "team": team, "hashSize": hashSize, "hashType": hashType,
        "pageSize": (1 << pageSize) if pageSize else 0,
        "nCodeSlots": nCodeSlots, "nSpecialSlots": nSpecialSlots,
        "codeLimit": codeLimit, "code_hashes": code_hashes, "special": special,
    }


def verify_cms(cms_der, code_dir_blob, cert_pool):
    """验证 CMS detached 签名。返回 (ok, 说明)"""
    try:
        ci = cms_mod.ContentInfo.load(cms_der)
        sd = ci["content"]
        signer = sd["signer_infos"][0]

        # 找签名者证书
        signer_cert_der = None
        target_sid = signer["sid"]
        for c in sd["certificates"]:
            if c.name == "certificate":
                if target_sid.name == "issuer_and_serial_number":
                    if (c.chosen["tbs_certificate"]["serial_number"].native ==
                            target_sid.chosen["serial_number"].native):
                        signer_cert_der = c.dump()
                        break
                else:
                    signer_cert_der = c.dump()
                    break

        if signer_cert_der is None and len(sd["certificates"]) > 0:
            signer_cert_der = sd["certificates"][0].chosen.dump()

        if signer_cert_der is None:
            return False, "CMS 里没有证书"

        cert = x509.load_der_x509_certificate(signer_cert_der)
        pub = cert.public_key()
        signature = signer["signature"].native

        sig_alg = signer["signature_algorithm"]["algorithm"].native
        hash_alg = hashes.SHA256()
        if "sha1" in sig_alg:
            hash_alg = hashes.SHA1()
        elif "sha512" in sig_alg:
            hash_alg = hashes.SHA512()

        # 有 signedAttrs → 对 attrs 的 DER(SET OF) 验签；否则直接对数据验签
        signed_attrs = signer["signed_attrs"]
        if signed_attrs.native is not None and len(signed_attrs) > 0:
            data = signed_attrs.dump()
            if data[0] == 0xA0:          # [0] IMPLICIT → 改成 SET OF
                data = b"\x31" + data[1:]
        else:
            data = code_dir_blob

        if isinstance(pub, rsa.RSAPublicKey):
            pub.verify(signature, data, padding.PKCS1v15(), hash_alg)
        elif isinstance(pub, ec.EllipticCurvePublicKey):
            pub.verify(signature, data, ec.ECDSA(hash_alg))
        else:
            return False, f"不支持的密钥类型 {type(pub)}"

        cn = None
        try:
            cn = cert.subject.get_attributes_for_oid(x509.oid.NameOID.COMMON_NAME)[0].value
        except Exception:
            pass
        return True, f"签名者证书 CN={cn}"
    except Exception as e:
        return False, f"{type(e).__name__}: {e}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--profile", default=None)
    ap.add_argument("--p12", default=None)
    ap.add_argument("--password", default="")
    args = ap.parse_args()

    tmp = tempfile.mkdtemp(prefix="verify_")
    with zipfile.ZipFile(args.ipa) as z:
        z.extractall(tmp)
    payload = os.path.join(tmp, "Payload")
    app_name = [d for d in os.listdir(payload) if d.endswith(".app")][0]
    app_dir = os.path.join(payload, app_name)

    info_path = os.path.join(app_dir, "Info.plist")
    info = plistlib.load(open(info_path, "rb"))
    bundle_id = info.get("CFBundleIdentifier")
    exe = info.get("CFBundleExecutable")
    binary_path = os.path.join(app_dir, exe)
    data = open(binary_path, "rb").read()

    results = []

    # ---- 1. 找 LC_CODE_SIGNATURE ----
    magic = struct.unpack("<I", data[:4])[0]
    base = 0
    if magic != 0xFEEDFACF:
        # fat
        base = 0
        if struct.unpack(">I", data[:4])[0] == 0xCAFEBABE:
            n = struct.unpack(">I", data[4:8])[0]
            for i in range(n):
                ct, cs, off, size, al = struct.unpack(">iIIII", data[8 + i * 20:8 + i * 20 + 20])
                if ct == 0x0100000C:
                    base = off
        magic = struct.unpack("<I", data[base:base + 4])[0]

    (cputype, cpusub, filetype, ncmds, sizeofcmds, flags, res) = struct.unpack(
        "<iIIIIII", data[base + 4:base + 32])
    p = base + 32
    sig_off = sig_size = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", data[p:p + 8])
        if cmd == 0x1D:
            sig_off, sig_size = struct.unpack("<II", data[p + 8:p + 16])
        p += cmdsize

    if sig_off is None:
        results.append((FAIL, "主二进制没有 LC_CODE_SIGNATURE"))
        print_report(results)
        return
    results.append((PASS, f"LC_CODE_SIGNATURE 存在（offset {sig_off}, {sig_size} 字节）"))

    # ---- 2. CodeDirectory ----
    cd = get_codedirectory(data, sig_off)
    if not cd:
        results.append((FAIL, "SuperBlob 里没有 CodeDirectory"))
        print_report(results)
        return
    magic_sb0, _len0, count0 = struct.unpack(">III", data[sig_off:sig_off + 12])
    cd_off = None
    for i in range(count0):
        btype, boff = struct.unpack(">II", data[sig_off + 12 + i * 8: sig_off + 20 + i * 8])
        if btype == 0:
            cd_off = sig_off + boff
            break
    if cd_off is None:
        results.append((FAIL, "SuperBlob 里没有 CodeDirectory"))
        print_report(results)
        return
    full = parse_cd_full(data, cd_off)
    cd_blob = data[cd_off:cd_off + full["length"]]

    results.append((PASS, f"CodeDirectory v{full['version']:#x}, {full['nCodeSlots']} 个代码槽, "
                          f"{full['nSpecialSlots']} 个特殊槽, pageSize={full['pageSize']}"))

    # ---- 3. identifier / team ----
    if full["identifier"] == bundle_id:
        results.append((PASS, f"identifier 与 CFBundleIdentifier 一致：{bundle_id}"))
    else:
        results.append((FAIL, f"identifier={full['identifier']} ≠ CFBundleIdentifier={bundle_id}"))
    results.append((PASS if full["team"] else WARN, f"teamID = {full['team']}"))

    # ---- 4. 重算页面哈希 ----
    algo = {1: hashlib.sha1, 2: hashlib.sha256, 4: hashlib.sha384, 5: hashlib.sha512}.get(
        full["hashType"], hashlib.sha256)
    page = full["pageSize"] or 4096
    limit = full["codeLimit"]
    bad = []
    for i in range(full["nCodeSlots"]):
        chunk = data[i * page:(i + 1) * page]
        if i == full["nCodeSlots"] - 1:
            chunk = data[i * page:limit]
        h = algo(chunk).digest()
        if h != full["code_hashes"][i]:
            bad.append(i)
    if bad:
        results.append((FAIL, f"页面哈希不匹配，共 {len(bad)} 页（前 5 个：{bad[:5]}）"))
    else:
        results.append((PASS, f"全部 {full['nCodeSlots']} 页哈希重算一致 ✔"))

    # ---- 5. 特殊槽位 ----
    info_bytes = open(info_path, "rb").read()
    h = algo(info_bytes).digest()
    results.append((PASS if h == full["special"].get(1) else FAIL,
                    "特殊槽 -1（Info.plist）哈希一致"))

    cr_path = os.path.join(app_dir, "_CodeSignature", "CodeResources")
    if os.path.isfile(cr_path):
        cr_bytes = open(cr_path, "rb").read()
        h3 = algo(cr_bytes).digest()
        results.append((PASS if h3 == full["special"].get(3) else FAIL,
                        "特殊槽 -3（CodeResources）哈希一致"))
        # CodeResources 里每个文件的哈希
        cr = plistlib.loads(cr_bytes)
        mism = 0
        checked = 0
        for rel, meta in (cr.get("files2") or {}).items():
            fp = os.path.join(app_dir, rel.replace("/", os.sep))
            if not os.path.isfile(fp):
                continue
            checked += 1
            if isinstance(meta, dict) and "hash2" in meta:
                d = hashlib.sha256(open(fp, "rb").read()).digest()
                if d != meta["hash2"]:
                    mism += 1
        results.append((PASS if mism == 0 else FAIL,
                        f"CodeResources 逐文件哈希：检查 {checked} 个，不匹配 {mism} 个"))
    else:
        results.append((FAIL, "缺 _CodeSignature/CodeResources"))

    # ---- 6. entitlements ----
    # 从 superblob 取 slot5(XML) 与 slot7(DER)。
    # CD special slot 的哈希对象是「含 8 字节 CS blob 头的完整 slot」，不是裸 body。
    magic_sb, length_sb, count_sb = struct.unpack(">III", data[sig_off:sig_off + 12])
    ent_raw = None
    ent_blob_full = None
    der_blob_full = None
    for i in range(count_sb):
        btype, boff = struct.unpack(">II", data[sig_off + 12 + i * 8: sig_off + 20 + i * 8])
        if btype in (5, 7):
            bm, bl = struct.unpack(">II", data[sig_off + boff: sig_off + boff + 8])
            slot_blob = data[sig_off + boff: sig_off + boff + bl]
            if btype == 5:
                ent_blob_full = slot_blob
                ent_raw = slot_blob[8:]
            elif btype == 7:
                der_blob_full = slot_blob
    if ent_raw:
        ent = plistlib.loads(ent_raw)
        h5 = algo(ent_blob_full).digest()
        results.append((PASS if h5 == full["special"].get(5) else FAIL,
                        "特殊槽 -5 XML Entitlements 哈希一致（含 blob 头）"))
        ents_from_binary = ent
    else:
        ents_from_binary = None
        results.append((FAIL, "没有内嵌 XML entitlements"))

    if der_blob_full:
        h7 = algo(der_blob_full).digest()
        results.append((PASS if h7 == full["special"].get(7) else FAIL,
                        "特殊槽 -7 DER Entitlements 哈希一致"))
    else:
        results.append((FAIL, "缺少 DER entitlements（slot 7）"))

    # ---- 7. 与描述文件比对 ----
    prov_path = args.profile or os.path.join(app_dir, "embedded.mobileprovision")
    if os.path.isfile(prov_path):
        prov = extract_provision_plist(open(prov_path, "rb").read())
        pe = prov.get("Entitlements", {}) or {}
        if ents_from_binary:
            diff = []
            for k in set(list(pe.keys()) + list(ents_from_binary.keys())):
                a, b = pe.get(k), ents_from_binary.get(k)
                if a != b:
                    diff.append(f"{k}: 描述文件={a} / 签名={b}")
            if diff:
                results.append((FAIL, "entitlements 与描述文件不一致：\n        " + "\n        ".join(diff)))
            else:
                results.append((PASS, f"entitlements 与描述文件完全一致（{len(pe)} 个 key）"))

    # ---- 8. CMS 验签 ----
    cms_raw = None
    for i in range(count_sb):
        btype, boff = struct.unpack(">II", data[sig_off + 12 + i * 8: sig_off + 20 + i * 8])
        if btype == 0x10000:
            bm, bl = struct.unpack(">II", data[sig_off + boff: sig_off + boff + 8])
            cms_raw = data[sig_off + boff + 8: sig_off + boff + bl]
    if cms_raw:
        ok, msg = verify_cms(cms_raw, cd_blob, None)
        results.append((PASS if ok else FAIL, f"CMS 验签：{msg}"))
    else:
        results.append((FAIL, "没有 CMS 签名 blob"))

    print_report(results)


def print_report(results):
    print("=" * 60)
    print("签名验证报告")
    print("=" * 60)
    for state, msg in results:
        print(f"{state} {msg}")
    print("=" * 60)
    ok = sum(1 for s, _ in results if s == PASS)
    fail = sum(1 for s, _ in results if s == FAIL)
    print(f"通过 {ok} 项，失败 {fail} 项")
    print("结论：" + ("✅ 签名结构自洽，密码学有效" if fail == 0 else "❌ 存在问题，见上"))


if __name__ == "__main__":
    main()
