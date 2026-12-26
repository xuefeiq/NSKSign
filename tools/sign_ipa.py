#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
纯 Python 的 Mach-O / IPA 签名器（Windows 可跑）。

做的事和 zsign 一样，只是用 cryptography 代替 OpenSSL 的 C 接口：
  1. 清旧签名（_CodeSignature / embedded.mobileprovision / SC_Info）
  2. 改 Info.plist 的 CFBundleIdentifier
  3. 解析描述文件 → 生成 entitlements
  4. 对每个 Mach-O：算页面哈希 → 建 CodeDirectory → 建 Requirements
     → CMS 签名 → 组装 SuperBlob → 追加到文件尾 → 挂上 LC_CODE_SIGNATURE
  5. 生成 _CodeSignature/CodeResources
  6. 重新打包 IPA

用法：
    python sign_ipa.py --ipa in.ipa --p12 a.p12 --password <p12密码> \
        --profile b.mobileprovision --out out.ipa
"""

import argparse
import os
import sys
import shutil
import struct
import hashlib
import plistlib
import zipfile
import tempfile
import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from inspect_ipa_signature import extract_provision_plist

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.serialization import pkcs12, pkcs7, Encoding
from cryptography.x509.oid import NameOID
from cryptography import x509

# ---------------- 常量 ----------------
MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D
LC_ENCRYPTION_INFO_64 = 0x2C
PAGE = 4096

CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSMAGIC_REQUIREMENT = 0xFADE0C00
CSMAGIC_REQUIREMENTS = 0xFADE0C01
CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171
CSMAGIC_EMBEDDED_DER_ENTITLEMENTS = 0xFADE7172
CSMAGIC_BLOBWRAPPER = 0xFADE0B01

CSSLOT_CODEDIRECTORY = 0
CSSLOT_REQUIREMENTS = 2
CSSLOT_ENTITLEMENTS = 5
CSSLOT_DER_ENTITLEMENTS = 7
CSSLOT_SIGNATURESLOT = 0x10000

# Requirement opcodes
opIdent = 2
opAppleGenericAnchor = 15
opAnd = 6
opCertField = 11
matchEqual = 1

STRIP = {"beta-reports-active"}


def align(n, a=PAGE):
    return (n + a - 1) // a * a


# ============================================================
# Mach-O 解析
# ============================================================

class MachO:
    def __init__(self, path):
        self.path = path
        self.data = bytearray(open(path, "rb").read())
        self.base = 0
        self.is_fat = False

        magic_be = struct.unpack(">I", self.data[:4])[0]
        if magic_be in (0xCAFEBABE, 0xCAFEBABF):
            self.is_fat = True
            n = struct.unpack(">I", self.data[4:8])[0]
            chosen = None
            for i in range(n):
                off = 8 + i * 20
                ct, cs, offset, size, al = struct.unpack(">iIIII", self.data[off:off + 20])
                if ct == 0x0100000C:
                    chosen = (ct, offset, size)
            if chosen is None:
                ct, cs, offset, size, al = struct.unpack(">iIIII", self.data[8:28])
                chosen = (ct, offset, size)
            self.base = chosen[1]
            self.slice_size = chosen[2]

        self._parse()

    def _parse(self):
        d = self.data
        b = self.base
        magic = struct.unpack("<I", d[b:b + 4])[0]
        if magic != MH_MAGIC_64:
            raise ValueError(f"{self.path} 不是 64 位 little-endian Mach-O (magic=0x{magic:08x})")
        (self.cputype, self.cpusub, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags, _) = struct.unpack("<iIIIIII", d[b + 4:b + 32])

        p = b + 32
        self.cmds = []
        self.segments = []
        self.sig_off = None
        self.sig_size = None
        self.min_section_off = None
        self.linkedit = None
        self.cryptid = 0

        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack("<II", d[p:p + 8])
            entry = {"cmd": cmd, "size": cmdsize, "off": p}
            if cmd == LC_SEGMENT_64:
                segname = d[p + 8:p + 24].rstrip(b"\x00").decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack("<QQQQ", d[p + 24:p + 56])
                nsects = struct.unpack("<I", d[p + 64:p + 68])[0]
                entry.update(segname=segname, vmaddr=vmaddr, vmsize=vmsize,
                             fileoff=fileoff, filesize=filesize, nsects=nsects)
                self.segments.append(entry)
                if segname == "__LINKEDIT":
                    self.linkedit = entry
                # sections（section_64: offset 字段在 +48）
                sp = p + 72
                for _s in range(nsects):
                    sectname = d[sp:sp + 16].rstrip(b"\x00").decode()
                    s_off = struct.unpack("<I", d[sp + 48:sp + 52])[0]
                    if s_off > 0:
                        if self.min_section_off is None or s_off < self.min_section_off:
                            self.min_section_off = s_off
                    sp += 80
            elif cmd == LC_CODE_SIGNATURE:
                self.sig_off, self.sig_size = struct.unpack("<II", d[p + 8:p + 16])
            elif cmd == LC_ENCRYPTION_INFO_64:
                self.cryptid = struct.unpack("<I", d[p + 16:p + 20])[0]
            self.cmds.append(entry)
            p += cmdsize

        self.lc_end = b + 32 + self.sizeofcmds

    def strip_signature(self):
        """去掉已有的签名数据与 LC_CODE_SIGNATURE"""
        if self.sig_off is None:
            return
        d = self.data
        # 从 load commands 里删掉这条 cmd
        p = self.base + 32
        new_cmds = bytearray()
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack("<II", d[p:p + 8])
            if cmd != LC_CODE_SIGNATURE:
                new_cmds += d[p:p + cmdsize]
            p += cmdsize
        # 重写 load commands 区
        d[self.base + 32:self.base + 32 + self.sizeofcmds] = bytes(new_cmds).ljust(self.sizeofcmds, b"\x00")
        self.sizeofcmds = len(new_cmds)
        self.ncmds -= 1
        struct.pack_into("<II", d, self.base + 16, self.ncmds, self.sizeofcmds)
        # 截断尾部签名数据
        if self.sig_off and self.sig_off < len(d):
            del d[self.sig_off:]
        self.sig_off = None
        self.sig_size = None
        self._parse()


def _req_padded(s: bytes) -> bytes:
    """zsign 风格：uint32 长度 + 数据 + 零填充到 4 字节对齐"""
    out = struct.pack(">I", len(s)) + s
    out += b"\x00" * ((4 - len(s) % 4) % 4)
    return out


def build_requirements(identifier: str, subject_cn: str) -> bytes:
    """与 zsign SlotBuildRequirements 完全一致的 designated requirement：
       identifier "X" and anchor apple generic
         and certificate leaf[subject.CN] = "CN"
         and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */

    与 zsign 逐字节一致的要点：padded 字符串、slot 0=leaf / 1=intermediate、
    matchEqual=1 / matchExists=0、外层 CSMAGIC_REQUIREMENTS(type=3, off=20)。"""
    wwdr_oid = bytes.fromhex("2a864886f76364060201")  # 1.2.840.113635.100.6.2.1

    def be32(v):
        return struct.pack(">I", v & 0xFFFFFFFF)

    expr = bytearray()
    expr += be32(1)                                     # exprForm
    expr += be32(6)                                     # opAnd #1
    expr += be32(2) + _req_padded(identifier.encode())  # opIdent
    expr += be32(6)                                     # opAnd #2
    expr += be32(15)                                    # opAppleGenericAnchor
    expr += be32(6)                                     # opAnd #3
    # opCertField: certificate leaf[subject.CN] = "<CN>"
    expr += be32(11) + be32(0) + _req_padded(b"subject.CN") + be32(1) + _req_padded(subject_cn.encode())
    # opCertGeneric: certificate 1[field.1.2.840.113635.100.6.2.1] exists
    expr += be32(14) + be32(1) + _req_padded(wwdr_oid) + be32(0)

    req_len = 8 + len(expr)
    out = bytearray()
    out += be32(CSMAGIC_REQUIREMENTS) + be32(20 + req_len) + be32(1) + be32(3) + be32(20)
    out += be32(CSMAGIC_REQUIREMENT) + be32(req_len) + expr
    return bytes(out)


def build_codedirectory(code_hashes, ident, team_id, special_slots, code_limit,
                        hash_size=32, hash_type=2, page_log2=12, version=0x20400,
                        exec_base=0, exec_limit=0, exec_flags=0):
    """
    special_slots: dict {slot_no: hash_bytes}   1=Info.plist, 2=Requirements,
                   3=CodeResources, 5=Entitlements

    version 0x20400 起必须带 execSegBase/Limit/Flags（iOS 15+ 校验），
    否则新系统可能把包判成「开发者需要更新」。
    """
    ident_b = ident.encode() + b"\x00"
    team_b = (team_id.encode() + b"\x00") if team_id else b""

    n_special = max(special_slots.keys()) if special_slots else 0
    n_code = len(code_hashes)

    # header 长度
    header_len = 44          # 到 spare2
    scatter_off = header_len if version >= 0x20100 else 0
    header_len += 4          # scatterOffset
    if version >= 0x20200:
        header_len += 4      # teamOffset
        header_len += 4      # spare3
        header_len += 8      # codeLimit64
    if version >= 0x20400:
        header_len += 8      # execSegBase
        header_len += 8      # execSegLimit
        header_len += 8      # execSegFlags

    ident_off = header_len
    team_off = ident_off + len(ident_b) if team_b else 0
    hash_start = ident_off + len(ident_b) + len(team_b)
    hash_off = hash_start + n_special * hash_size

    total = hash_off + n_code * hash_size
    buf = bytearray(total)

    struct.pack_into(">IIIIIIIII", buf, 0,
                     CSMAGIC_CODEDIRECTORY, total, version, 0,
                     hash_off, ident_off, n_special, n_code, code_limit)
    struct.pack_into(">BBBB", buf, 36, hash_size, hash_type, 0, page_log2)
    struct.pack_into(">I", buf, 40, 0)        # spare2
    if version >= 0x20100:
        struct.pack_into(">I", buf, 44, 0)    # scatterOffset
    if version >= 0x20200:
        struct.pack_into(">I", buf, 48, team_off)
        struct.pack_into(">I", buf, 52, 0)    # spare3
        # 与 zsign 一致：codeLimit 在 32 位范围内时 codeLimit64 留 0
        struct.pack_into(">Q", buf, 56, 0)    # codeLimit64
    if version >= 0x20400:
        struct.pack_into(">Q", buf, 64, exec_base)
        struct.pack_into(">Q", buf, 72, exec_limit)
        struct.pack_into(">Q", buf, 80, exec_flags)

    buf[ident_off:ident_off + len(ident_b)] = ident_b
    if team_b:
        buf[team_off:team_off + len(team_b)] = team_b

    # special slots：-1 紧邻 hash_off，往前排
    for slot_no, h in special_slots.items():
        pos = hash_off - slot_no * hash_size
        buf[pos:pos + hash_size] = h

    # code slots
    for i, h in enumerate(code_hashes):
        pos = hash_off + i * hash_size
        buf[pos:pos + hash_size] = h

    return bytes(buf)


def cms_sign(payload: bytes, cert, key, chain) -> bytes:
    b = pkcs7.PKCS7SignatureBuilder().set_data(payload)
    b = b.add_signer(cert, key, hashes.SHA256())
    for c in chain:
        b = b.add_certificate(c)
    return b.sign(Encoding.DER, [pkcs7.PKCS7Options.DetachedSignature,
                                 pkcs7.PKCS7Options.Binary])


def _der_len(n):
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def _der_value(v):
    if isinstance(v, bool):
        return b"\x01\x01\xff" if v else b"\x01\x01\x00"
    if isinstance(v, str):
        b = v.encode("utf-8")
        return b"\x0c" + _der_len(len(b)) + b
    if isinstance(v, int):
        body = b"\x00" if v == 0 else v.to_bytes((v.bit_length() + 7) // 8, "big")
        if body and body[0] & 0x80:
            body = b"\x00" + body
        return b"\x02" + _der_len(len(body)) + body
    if isinstance(v, (list, tuple)):
        body = b"".join(_der_value(x) for x in v)
        return b"\x30" + _der_len(len(body)) + body
    if isinstance(v, dict):
        body = b"".join(_der_entry(k, v[k]) for k in v)
        return b"\x31" + _der_len(len(body)) + body
    raise TypeError(f"unsupported DER entitlement type: {type(v)}")


def _der_entry(k, v):
    kb = k.encode("utf-8")
    key = b"\x0c" + _der_len(len(kb)) + kb
    inner = key + _der_value(v)
    return b"\x30" + _der_len(len(inner)) + inner


def build_der_entitlements_blob(ent_plist: dict) -> bytes:
    """生成 slot7 的完整 DER entitlements CS blob（含 8 字节头）。
    外层 SET(0x31)，每个 key/value 一个 SEQUENCE(0x30)。
    条目顺序保持 plist 原序（与 zsign / 全能签金标准逐字节同序，不做重排）。"""
    entries = [_der_entry(k, ent_plist[k]) for k in ent_plist]
    body = b"".join(entries)
    outer = b"\x31" + _der_len(len(body)) + body
    return struct.pack(">II", CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, 8 + len(outer)) + outer


def build_superblob(blobs):
    """blobs: [(slot_type, bytes)]"""
    header_len = 12 + 8 * len(blobs)
    offset = header_len
    entries = []
    body = b""
    for slot_type, blob in blobs:
        entries.append((slot_type, offset))
        body += blob
        offset += len(blob)
    total = header_len + len(body)
    out = bytearray(struct.pack(">III", CSMAGIC_EMBEDDED_SIGNATURE, total, len(blobs)))
    for slot_type, off in entries:
        out += struct.pack(">II", slot_type, off)
    out += body
    return bytes(out)


def sign_macho(mo: MachO, identifier, team_id, subject_cn, ent_bytes, info_bytes,
               resource_bytes, cert, key, chain, reserve=None):
    """对单个 Mach-O 完成签名，返回 (签名后完整字节, SuperBlob 长度)

    顺序很关键（违反了就会有"页面哈希不匹配"）：
      1. 插入 LC_CODE_SIGNATURE 占位
      2. **先**用预留空间把 __LINKEDIT 的 vmsize/filesize 定死，并补齐文件
      3. 再算页面哈希（此时被哈希的内容已经是最终内容）
      4. 建 CodeDirectory / CMS
      5. 把签名块覆盖写到 codeLimit 处（不再改动前面任何字节）

    identifier / info_bytes 必须是"当前这个 bundle"自己的（appex 用自己的
    bundle id 与自己的 Info.plist，不能用主 App 的）。
    """
    mo.strip_signature()
    d = mo.data
    original_len = len(d)

    # 1. 插入 LC_CODE_SIGNATURE
    room = (mo.min_section_off or (mo.lc_end + 16)) - mo.lc_end
    if room < 16:
        raise RuntimeError(f"load commands 空间不足（空隙 {room} 字节），无法插入 LC_CODE_SIGNATURE")

    sig_slot_off = mo.lc_end
    struct.pack_into("<IIII", d, sig_slot_off, LC_CODE_SIGNATURE, 16, 0, 0)
    struct.pack_into("<II", d, mo.base + 16, mo.ncmds + 1, mo.sizeofcmds + 16)

    # 2. 定 codeLimit，并按预留值锁定 __LINKEDIT
    code_limit = align(original_len, PAGE)

    # __TEXT 执行段信息（CodeDirectory v0x20400 的 execSeg 字段）
    # 权威实现（zsign signing.cpp）：execSegBase 固定写 0；
    # execSegLimit = __TEXT 段 vmsize；任何 MH_EXECUTE（含 appex 二进制）
    # 都带 CS_EXECSEG_MAIN_BINARY（zsign 对 appex 也是 1，已对金标准核对）。
    text_seg = next((s for s in mo.segments if s["segname"] == "__TEXT"), None)
    exec_base = 0
    exec_limit = text_seg["vmsize"] if text_seg else code_limit
    exec_flags = 0x1 if mo.filetype == 2 else 0x0   # MH_EXECUTE → CS_EXECSEG_MAIN_BINARY
    if reserve is None:
        reserve = max(512 * 1024, original_len // 16)

    le = mo.linkedit
    if le:
        # segment_command_64: vmaddr+24, vmsize+32, fileoff+40, filesize+48
        new_size = align((code_limit + reserve) - le["fileoff"], PAGE)
        struct.pack_into("<Q", d, le["off"] + 32, new_size)   # vmsize
        struct.pack_into("<Q", d, le["off"] + 48, new_size)   # filesize
        target = le["fileoff"] + new_size
        if len(d) < target:
            d.extend(b"\x00" * (target - len(d)))
    else:
        target = code_limit + reserve
        if len(d) < target:
            d.extend(b"\x00" * (target - len(d)))

    # 3. 先建一个"占位"签名块，只为把 LC_CODE_SIGNATURE 的 dataoff/datasize 定下来
    #    （这两个字段本身落在第 0~2 页里，必须在算页面哈希之前写死）
    n_code = len(range(0, code_limit, PAGE))
    dummy_hashes = [b"\x00" * 32] * n_code
    reqs = build_requirements(identifier, subject_cn)
    ent_blob = struct.pack(">II", CSMAGIC_EMBEDDED_ENTITLEMENTS, 8 + len(ent_bytes)) + ent_bytes

    # DER 格式 entitlements（slot7）。CD 哈希与 SuperBlob 都用这个完整 blob。
    try:
        ent_plist = plistlib.loads(ent_bytes)
        der_blob = build_der_entitlements_blob(ent_plist)
    except Exception as e:
        raise RuntimeError(f"entitlements 转 DER 失败: {e}")

    zero32 = b"\x00" * 32
    cd_dummy = build_codedirectory(dummy_hashes, identifier, team_id,
                                   {1: zero32, 2: zero32, 3: zero32,
                                    5: zero32, 7: zero32}, code_limit,
                                   exec_base=exec_base, exec_limit=exec_limit,
                                   exec_flags=exec_flags)
    sig_dummy = cms_sign(cd_dummy, cert, key, chain)
    cms_blob = struct.pack(">II", CSMAGIC_BLOBWRAPPER, 8 + len(sig_dummy)) + sig_dummy

    probe_blob = build_superblob([
        (CSSLOT_CODEDIRECTORY, cd_dummy),
        (CSSLOT_REQUIREMENTS, reqs),
        (CSSLOT_ENTITLEMENTS, ent_blob),
        (CSSLOT_DER_ENTITLEMENTS, der_blob),
        (CSSLOT_SIGNATURESLOT, cms_blob),
    ])
    data_size = len(probe_blob)

    if code_limit + data_size > target:
        raise RuntimeError(f"预留空间不足（需要 {data_size}，预留 {target - code_limit}）")

    # 回填 dataoff / datasize —— 此后 load commands 区不再改动
    struct.pack_into("<II", d, sig_slot_off + 8, code_limit, data_size)

    # 4. 现在才算页面哈希（覆盖 [0, code_limit)，内容已经是最终形态）
    code_hashes = []
    for off in range(0, code_limit, PAGE):
        code_hashes.append(hashlib.sha256(bytes(d[off:off + PAGE])).digest())

    # 5. special slots + 真 CodeDirectory + 真 CMS
    # 注意：entitlements 的 CD 哈希对象是「含 8 字节 CS blob 头的完整 slot」，
    # 与金标准/zsign 一致；Info.plist、CodeResources 是普通文件，哈希裸字节。
    special = {
        1: hashlib.sha256(info_bytes).digest(),
        2: hashlib.sha256(reqs).digest(),
        3: hashlib.sha256(resource_bytes).digest(),
        5: hashlib.sha256(ent_blob).digest(),
        7: hashlib.sha256(der_blob).digest(),
    }
    cd = build_codedirectory(code_hashes, identifier, team_id, special, code_limit,
                             exec_base=exec_base, exec_limit=exec_limit,
                             exec_flags=exec_flags)
    if len(cd) != len(cd_dummy):
        raise RuntimeError(f"CodeDirectory 长度前后不一致（{len(cd_dummy)} → {len(cd)}）")

    signature = cms_sign(cd, cert, key, chain)
    if len(signature) != len(sig_dummy):
        raise RuntimeError(f"CMS 长度前后不一致（{len(sig_dummy)} → {len(signature)}）")
    cms_blob2 = struct.pack(">II", CSMAGIC_BLOBWRAPPER, 8 + len(signature)) + signature

    superblob = build_superblob([
        (CSSLOT_CODEDIRECTORY, cd),
        (CSSLOT_REQUIREMENTS, reqs),
        (CSSLOT_ENTITLEMENTS, ent_blob),
        (CSSLOT_DER_ENTITLEMENTS, der_blob),
        (CSSLOT_SIGNATURESLOT, cms_blob2),
    ])
    if len(superblob) != data_size:
        raise RuntimeError(f"SuperBlob 长度前后不一致（{data_size} → {len(superblob)}）")

    # 6. 覆盖写入签名块（codeLimit 处起），前面字节一个不动
    d[code_limit:code_limit + len(superblob)] = superblob

    return bytes(d), len(superblob)


# ============================================================
# CodeResources
# ============================================================

def hash_file(path):
    h1 = hashlib.sha1()
    h256 = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            h1.update(b)
            h256.update(b)
    return h1.digest(), h256.digest()


def rel_key(root, path):
    r = os.path.relpath(path, root).replace(os.sep, "/")
    return r


def is_macho_file(path):
    try:
        with open(path, "rb") as f:
            head = f.read(4)
    except Exception:
        return False
    if len(head) < 4:
        return False
    m = struct.unpack("<I", head)[0]
    mb = struct.unpack(">I", head)[0]
    return m == MH_MAGIC_64 or mb in (0xCAFEBABE, 0xCAFEBABF)


def _bundle_main_executable(bundle_dir):
    """bundle 的主可执行文件（CodeResources 不封存它，由 CodeDirectory 负责）"""
    try:
        pl = plistlib.load(open(os.path.join(bundle_dir, "Info.plist"), "rb"))
        exe = pl.get("CFBundleExecutable")
        if exe:
            return os.path.abspath(os.path.join(bundle_dir, exe))
    except Exception:
        pass
    return os.path.abspath(os.path.join(bundle_dir, os.path.splitext(os.path.basename(bundle_dir))[0]))


# 规则集与 zsign / 全能签成功包（CarWithin_1.2.2_20261226_114055.ipa）逐项一致
_CS_RULES = {
    "^.*": True,
    "^.*\\.lproj/": {"optional": True, "weight": 1000.0},
    "^.*\\.lproj/locversion.plist$": {"omit": True, "weight": 1100.0},
    "^Base\\.lproj/": {"weight": 1010.0},
    "^version.plist$": True,
}
_CS_RULES2 = {
    ".*\\.dSYM($|/)": {"weight": 11.0},
    "^(.*/)?\\.DS_Store$": {"omit": True, "weight": 2000.0},
    "^.*": True,
    "^.*\\.lproj/": {"optional": True, "weight": 1000.0},
    "^.*\\.lproj/locversion.plist$": {"omit": True, "weight": 1100.0},
    "^Base\\.lproj/": {"weight": 1010.0},
    "^Info\\.plist$": {"omit": True, "weight": 20.0},
    "^PkgInfo$": {"omit": True, "weight": 20.0},
    "^embedded\\.provisionprofile$": {"weight": 20.0},
    "^version\\.plist$": {"weight": 20.0},
}


def _is_lproj_path(key):
    return any(part.endswith(".lproj") for part in key.split("/")[:-1])


def build_coderesources(bundle_dir):
    """按 zsign / 全能签 的封存口径生成 CodeResources：
      - 封存本 bundle 内「除主可执行文件、本 bundle 自己的 _CodeSignature 目录」之外的所有文件
        （嵌套 appex 的二进制、它自己的 _CodeSignature/CodeResources 都作为普通文件封存，
         此前跳过 Mach-O 会导致规则 "^.*" 匹配到但没封存 → iOS 判「未封存内容」）
      - files 用 SHA1；files2 同时带 hash(SHA1)+hash2(SHA256)
      - Info.plist、PkgInfo 只进 files 不进 files2（rules2 里 omit）
      - .lproj/ 下的条目带 optional=True
    """
    main_exe = _bundle_main_executable(bundle_dir)
    files = {}
    files2 = {}
    for cur, dirs, names in os.walk(bundle_dir):
        if os.path.abspath(cur) == os.path.abspath(bundle_dir):
            dirs[:] = [d for d in dirs if d != "_CodeSignature"]
        dirs[:] = [d for d in dirs if not d.endswith(".dSYM")]
        for n in names:
            if n == ".DS_Store":
                continue
            p = os.path.join(cur, n)
            if os.path.abspath(p) == main_exe:
                continue
            key = rel_key(bundle_dir, p)
            h1, h256 = hash_file(p)
            lproj = _is_lproj_path(key)
            files[key] = {"hash": h1, "optional": True} if lproj else h1
            if key in ("Info.plist", "PkgInfo") or key.endswith("locversion.plist"):
                continue
            entry = {"hash": h1, "hash2": h256}
            if lproj:
                entry["optional"] = True
            files2[key] = entry

    data = {"files": files, "files2": files2,
            "rules": dict(_CS_RULES), "rules2": dict(_CS_RULES2)}
    return plistlib.dumps(data, fmt=plistlib.FMT_XML)


# ============================================================
# 主流程
# ============================================================

def build_entitlements(prov_ents, team_id, bundle_id, is_in_house):
    ents = dict(prov_ents)
    for k in STRIP:
        ents.pop(k, None)
    app_id = prov_ents.get("application-identifier")
    prefix = app_id.split(".", 1)[0] if app_id else None
    if app_id and prefix:
        suffix = app_id[len(prefix) + 1:]
        ents["application-identifier"] = f"{prefix}.{bundle_id}" if "*" in suffix else app_id
    else:
        ents["application-identifier"] = f"{team_id}.{bundle_id}"
    groups = ents.get("keychain-access-groups")
    if groups and prefix:
        ents["keychain-access-groups"] = [f"{prefix}.*" if g.endswith(".*") else g for g in groups]
    if "get-task-allow" not in ents:
        ents["get-task-allow"] = (not is_in_house)
    return ents


def resolve_bundle_id(original, prov_ents, override, is_in_house):
    if override and override.strip():
        return override.strip()
    if is_in_house:
        return original
    app_id = prov_ents.get("application-identifier")
    if app_id:
        parts = app_id.split(".", 1)
        if len(parts) == 2 and "*" not in parts[1]:
            return parts[1]
    return original


def find_machos(app_dir):
    """主二进制 + Frameworks/PlugIns 里的二进制"""
    out = []
    for cur, dirs, names in os.walk(app_dir):
        dirs[:] = [d for d in dirs if d != "_CodeSignature"]
        for n in names:
            p = os.path.join(cur, n)
            if is_macho_file(p):
                out.append(p)
    return out


def bundle_root_for(path):
    """向上找这个二进制所属的 bundle 目录（.app / .appex / .framework / .bundle）"""
    d = os.path.dirname(path)
    while d and os.path.dirname(d) != d:
        if d.endswith((".app", ".appex", ".framework", ".bundle", ".appex")):
            return d
        d = os.path.dirname(d)
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--p12", required=True)
    ap.add_argument("--password", default="")
    ap.add_argument("--profile", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--bundle-id", default=None)
    ap.add_argument("--work", default=None)
    args = ap.parse_args()

    work = args.work or tempfile.mkdtemp(prefix="nsksign_")
    print(f"工作目录: {work}")

    print("[1/6] 解包")
    with zipfile.ZipFile(args.ipa) as z:
        z.extractall(work)
    payload = os.path.join(work, "Payload")
    apps = [d for d in os.listdir(payload) if d.endswith(".app")]
    app_name = apps[0]
    app_dir = os.path.join(payload, app_name)

    print(f"[2/6] 解析证书")
    prov_raw = open(args.profile, "rb").read()
    prov = extract_provision_plist(prov_raw)
    prov_ents = prov.get("Entitlements", {}) or {}
    is_in_house = prov.get("ProvisionsAllDevices") is True
    team_ids = prov.get("TeamIdentifier") or []
    team_id = team_ids[0] if team_ids else ""
    key, cert, extras = pkcs12.load_key_and_certificates(
        open(args.p12, "rb").read(), args.password.encode())
    if cert is None or key is None:
        raise SystemExit("p12 里缺证书或私钥")
    # Requirements 里要写 subject.CN（与 zsign SlotBuildRequirements 一致）
    cn_attrs = cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)
    subject_cn = cn_attrs[0].value if cn_attrs else ""

    info_path = os.path.join(app_dir, "Info.plist")
    info = plistlib.load(open(info_path, "rb"))
    original_id = info.get("CFBundleIdentifier", "")
    final_id = resolve_bundle_id(original_id, prov_ents, args.bundle_id, is_in_house)
    print(f"      bundle id: {original_id} -> {final_id}")
    if final_id != original_id:
        info["CFBundleIdentifier"] = final_id
        plistlib.dump(info, open(info_path, "wb"), fmt=plistlib.FMT_BINARY)
    info_bytes = open(info_path, "rb").read()

    print("[3/6] 生成 entitlements")
    ents = build_entitlements(prov_ents, team_id, final_id, is_in_house)
    ent_bytes = plistlib.dumps(ents, fmt=plistlib.FMT_XML)
    open(os.path.join(work, "entitlements.plist"), "wb").write(ent_bytes)
    for k in sorted(ents):
        print(f"      {k} = {ents[k]}")

    print("[4/6] 放入 embedded.mobileprovision")
    shutil.copyfile(args.profile, os.path.join(app_dir, "embedded.mobileprovision"))
    # 嵌套 bundle（PlugIns/*.appex 等）同样必须有 embedded.mobileprovision，
    # 否则 iOS 校验嵌套代码签名时直接判 appex 无效（对比全能签成功包确认）。
    for cur, dirs, _names in os.walk(app_dir):
        for d in dirs:
            if d.endswith((".appex", ".xpc")):
                shutil.copyfile(args.profile, os.path.join(cur, d, "embedded.mobileprovision"))

    print("[5/6] [6/6] 逐层封存 + 签名（内层 appex 先签，外层再封存已签好的内层产物）")
    machos = find_machos(app_dir)
    # 清掉所有旧签名目录
    for cur, dirs, names in os.walk(app_dir):
        if "_CodeSignature" in dirs:
            shutil.rmtree(os.path.join(cur, "_CodeSignature"), ignore_errors=True)
            dirs.remove("_CodeSignature")

    # CMS 里必须带 Apple WWDR 中间证书，否则 iOS / 爱思预检走不通证书链，
    # 会表现为「无法验证 App」或「安装包不完整」。
    chain = [c for c in (extras or [])]
    chain_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                             "third_party", "certchain")
    if os.path.isdir(chain_dir):
        for f in sorted(os.listdir(chain_dir)):
            if not f.lower().endswith((".cer", ".crt", ".der")):
                continue
            try:
                chain.append(x509.load_der_x509_certificate(
                    open(os.path.join(chain_dir, f), "rb").read()))
            except Exception as e:
                print(f"      ⚠️ 证书链文件 {f} 加载失败：{e}")
    print(f"      证书链：叶子 + {len(chain)} 张中间/根证书")
    print(f"      找到 {len(machos)} 个 Mach-O")

    root_of = {p: (bundle_root_for(p) or app_dir) for p in machos}
    # 路径最长（最深）的嵌套 bundle 先签，app_dir 放最后
    roots = sorted(set(root_of.values()) | {app_dir}, key=lambda r: -len(r))
    for root in roots:
        # 1) 先给本层 bundle 生成 CodeResources（此时内层 bundle 已经签完，封存的是最终字节）
        cs = build_coderesources(root)
        csdir = os.path.join(root, "_CodeSignature")
        os.makedirs(csdir, exist_ok=True)
        open(os.path.join(csdir, "CodeResources"), "wb").write(cs)
        print(f"      CodeResources {os.path.relpath(root, app_dir)}: {len(cs)} 字节")
        # 2) 再签本层的可执行文件
        for p in [m for m in machos if root_of[m] == root]:
            mo = MachO(p)
            if mo.cryptid not in (0,):
                raise RuntimeError(f"{p} 是加密二进制（cryptid={mo.cryptid}），需先解密")
            # 每个 bundle 用自己的标识与 Info.plist（appex 不能套主 App 的！）
            if os.path.abspath(root) == os.path.abspath(app_dir):
                ident, info_b = final_id, info_bytes
            else:
                pl_b = open(os.path.join(root, "Info.plist"), "rb").read()
                ident = plistlib.loads(pl_b).get("CFBundleIdentifier", "")
                if final_id != original_id and ident.startswith(original_id + "."):
                    ident = final_id + ident[len(original_id):]
                info_b = pl_b
            signed, size = sign_macho(mo, ident, team_id, subject_cn, ent_bytes, info_b,
                                      cs, cert, key, chain)
            open(p, "wb").write(signed)
            print(f"      ✓ {os.path.relpath(p, work)}  ident={ident}  签名块 {size} 字节")

    print("打包")
    if os.path.exists(args.out):
        os.remove(args.out)
    with zipfile.ZipFile(args.out, "w", zipfile.ZIP_DEFLATED) as z:
        # 1. 目录条目必须先写。
        #    爱思助手等工具靠遍历 zip 条目判断包结构，少了 "Payload/xxx.app/" 这种
        #    目录条目就会报「安装包不完整」——原包有 10 个目录条目。
        dir_entries = []
        for cur, dirs, names in os.walk(work):
            rel = os.path.relpath(cur, work).replace(os.sep, "/")
            if rel != ".":
                dir_entries.append(rel)
        for rel in sorted(dir_entries, key=lambda x: (x.count("/"), x)):
            zi = zipfile.ZipInfo(rel + "/")
            zi.compress_type = zipfile.ZIP_STORED
            zi.create_system = 3                      # Unix，让权限位有效
            zi.external_attr = (0o040755 << 16) | 0x10
            z.writestr(zi, b"")

        # 2. 文件条目
        for cur, dirs, names in os.walk(work):
            for n in names:
                p = os.path.join(cur, n)
                rel = os.path.relpath(p, work).replace(os.sep, "/")
                if rel == "entitlements.plist":
                    continue
                with open(p, "rb") as f:
                    payload = f.read()
                zi = zipfile.ZipInfo(rel, date_time=datetime.datetime.now().timetuple()[:6])
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.create_system = 3
                # 可执行文件给 0755，其余 0644（Windows 打包会丢 Unix 权限位，必须显式设）
                zi.external_attr = (0o100755 if is_macho_file(p) else 0o100644) << 16
                z.writestr(zi, payload)
    print(f"完成: {args.out}  ({os.path.getsize(args.out)} 字节)")


if __name__ == "__main__":
    main()
