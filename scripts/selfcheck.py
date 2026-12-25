#!/usr/bin/env python3
"""
极简静态自检：检查 Swift/ObjC++ 源文件的括号配平与常见低级错误。
没有 Mac 的时候，这是最便宜的“能不能编”预检。

用法：python3 scripts/selfcheck.py
"""

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources"

PAIRS = {"(": ")", "[": "]", "{": "}"}
CLOSERS = {v: k for k, v in PAIRS.items()}


def strip_code(text: str) -> str:
    """去掉字符串、行注释、块注释，避免误判。"""
    out = []
    i, n = 0, len(text)
    in_str = in_line_c = in_block_c = False
    while i < n:
        c = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if in_line_c:
            if c == "\n":
                in_line_c = False
                out.append(c)
            i += 1
            continue
        if in_block_c:
            if c == "*" and nxt == "/":
                in_block_c = False
                i += 2
            else:
                i += 1
            continue
        if in_str:
            if c == "\\":
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == "/" and nxt == "/":
            in_line_c = True
            i += 2
            continue
        if c == "/" and nxt == "*":
            in_block_c = True
            i += 2
            continue
        if c == '"':
            in_str = True
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def check_file(path: Path):
    text = strip_code(path.read_text(encoding="utf-8"))
    stack = []
    line = 1
    for ch in text:
        if ch == "\n":
            line += 1
        if ch in PAIRS:
            stack.append((ch, line))
        elif ch in CLOSERS:
            if not stack:
                return f"{path.name}:{line} 多余的 {ch}"
            op, ln = stack.pop()
            if op != CLOSERS[ch]:
                return f"{path.name}:{line} {ch} 与第 {ln} 行的 {op} 不匹配"
    if stack:
        op, ln = stack[-1]
        return f"{path.name}:{ln} {op} 未闭合"
    return None


def main():
    files = sorted(list(SOURCES.rglob("*.swift")) +
                   list(SOURCES.rglob("*.h")) +
                   list(SOURCES.rglob("*.mm")) +
                   list(SOURCES.rglob("*.cpp")))
    if not files:
        print("没找到源文件")
        return 1

    bad = 0
    for f in files:
        err = check_file(f)
        rel = f.relative_to(ROOT)
        if err:
            print(f"✗ {rel}  {err}")
            bad += 1
        else:
            print(f"✓ {rel}")

    print()
    print(f"共 {len(files)} 个文件，{len(files) - bad} 通过，{bad} 失败")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
