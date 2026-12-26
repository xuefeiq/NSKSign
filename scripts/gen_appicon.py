#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""用纯标准库生成「无忧签」App 图标（1024x1024 PNG，无 alpha）。

用法： python3 scripts/gen_appicon.py <输出路径.png>

设计：蓝青渐变底 + 白色盾牌 + 蓝色对勾（“签名安全/无忧”）。
不依赖 Pillow，CI 的 macOS runner 直接 python3 即可跑。
"""

import math
import struct
import sys
import zlib

W = H = 1024


def clamp01(x):
    return 0.0 if x < 0.0 else (1.0 if x > 1.0 else x)


def lerp(a, b, t):
    return a + (b - a) * t


def shield_inside(u, v):
    """盾牌布尔测试（以画布中心为原点，u 向右、v 向下）。"""
    half = 300.0
    top = -335.0
    mid = 55.0
    bottom = 365.0
    r = 96.0
    if v < top or v > bottom or abs(u) > half:
        return False
    if v <= mid:
        # 上半：圆角矩形（只圆上方两角）
        if v < top + r and abs(u) > half - r:
            cx = half - r
            cy = top + r
            return (abs(u) - cx) ** 2 + (v - cy) ** 2 <= r * r
        return True
    # 下半：宽度随高度收窄成盾牌尖底
    t = (v - mid) / (bottom - mid)
    hw = half * (1.0 - t ** 1.9) ** 0.72
    return abs(u) <= hw


def seg_dist(px, py, ax, ay, bx, by):
    vx, vy = bx - ax, by - ay
    wx, wy = px - ax, py - ay
    L2 = vx * vx + vy * vy
    t = 0.0 if L2 == 0 else clamp01((wx * vx + wy * vy) / L2)
    dx, dy = px - (ax + t * vx), py - (ay + t * vy)
    return math.hypot(dx, dy)


def check_dist(u, v):
    """对勾到最近线段的距离。"""
    d1 = seg_dist(u, v, -138.0, 6.0, -38.0, 108.0)
    d2 = seg_dist(u, v, -38.0, 108.0, 168.0, -108.0)
    return min(d1, d2)


def build_pixels():
    # 背景渐变端点（RGB）
    c_tl = (38, 86, 255)
    c_br = (22, 191, 233)
    rows = []
    for y in range(H):
        row = bytearray()
        row.append(0)  # PNG filter: None
        fy = y / (H - 1)
        vy = y + 0.5 - H / 2.0
        for x in range(W):
            fx = x / (W - 1)
            u = x + 0.5 - W / 2.0
            # 对角渐变
            t = clamp01((fx + fy) * 0.5)
            bg = (
                lerp(c_tl[0], c_br[0], t),
                lerp(c_tl[1], c_br[1], t),
                lerp(c_tl[2], c_br[2], t),
            )
            # 左上角柔和高光
            hd = math.hypot(u + 230.0, vy + 300.0)
            hl = clamp01(1.0 - hd / 620.0) ** 2 * 0.16
            bg = (
                bg[0] + (255 - bg[0]) * hl,
                bg[1] + (255 - bg[1]) * hl,
                bg[2] + (255 - bg[2]) * hl,
            )

            r, g, b = bg

            # 盾牌：2x2 超采样做抗锯齿
            cov = 0.0
            for sy in (-0.25, 0.25):
                for sx in (-0.25, 0.25):
                    if shield_inside(u + sx, vy + sy):
                        cov += 0.25
            if cov > 0.0:
                # 盾牌白色（底部带一点点淡蓝）
                sh_t = clamp01((vy + 335.0) / 700.0)
                sr = lerp(255.0, 236.0, sh_t)
                sg = lerp(255.0, 245.0, sh_t)
                sb = 255.0
                r = lerp(r, sr, cov)
                g = lerp(g, sg, cov)
                b = lerp(b, sb, cov)

                # 对勾（只画在盾牌内部）
                d = check_dist(u, vy)
                half_thick = 34.0
                cc = clamp01(half_thick - d + 0.5)
                if cc > 0.0:
                    kc = (26, 92, 240)
                    r = lerp(r, kc[0], cc)
                    g = lerp(g, kc[1], cc)
                    b = lerp(b, kc[2], cc)

            row.append(int(round(clamp01(r / 255.0) * 255)))
            row.append(int(round(clamp01(g / 255.0) * 255)))
            row.append(int(round(clamp01(b / 255.0) * 255)))
        rows.append(bytes(row))
    return rows


def write_png(path, rows):
    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    raw = b"".join(rows)
    ihdr = struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0)  # 8-bit RGB
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", ihdr)
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "icon-1024.png"
    write_png(out, build_pixels())
    print("wrote", out)


if __name__ == "__main__":
    main()
