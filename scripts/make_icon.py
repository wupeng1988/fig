#!/usr/bin/env python3
"""生成 fig 应用图标：切开的无花果（透明背景），输出 vendor/AppIcon.png 和 AppIcon.icns。"""
import math
import random
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
VENDOR = ROOT / "vendor"
BASE = 1024
SS = 4  # 超采样倍数
S = BASE * SS


def cubic(p0, c1, c2, p1, steps=64):
    pts = []
    for i in range(1, steps + 1):
        t = i / steps
        u = 1 - t
        x = u**3 * p0[0] + 3 * u * u * t * c1[0] + 3 * u * t * t * c2[0] + t**3 * p1[0]
        y = u**3 * p0[1] + 3 * u * u * t * c1[1] + 3 * u * t * t * c2[1] + t**3 * p1[1]
        pts.append((x, y))
    return pts


def fig_outline(scale=1.0, center=(512, 680)):
    """返回无花果半剖面轮廓（1024 坐标系）。"""
    top = (512, 136)
    right = [top]
    segs = [
        ((542, 142), (562, 196), (612, 252)),
        ((688, 326), (782, 410), (830, 512)),
        ((868, 594), (882, 704), (856, 784)),
        ((818, 890), (684, 950), (512, 950)),
    ]
    p = top
    for c1, c2, p1 in segs:
        right += cubic(p, c1, c2, p1)
        p = p1
    left = [(1024 - x, y) for x, y in reversed(right[1:-1])]
    pts = right + left
    if scale != 1.0:
        cx, cy = center
        pts = [(cx + (x - cx) * scale, cy + (y - cy) * scale) for x, y in pts]
    return pts


def scaled(pts, k):
    return [(x * k, y * k) for x, y in pts]


def radial_fill(size, center, rx, ry, stops, mask_img):
    """按椭圆归一化距离生成渐变填充，并用 mask 蒙版。"""
    yy, xx = np.mgrid[0:size, 0:size].astype(np.float32)
    e = np.sqrt(((xx - center[0]) / rx) ** 2 + ((yy - center[1]) / ry) ** 2)
    e = np.clip(e, 0, 1)
    out = np.zeros((size, size, 4), dtype=np.float32)
    ts = np.array([s[0] for s in stops], dtype=np.float32)
    cs = np.array([s[1] for s in stops], dtype=np.float32)
    for ch in range(3):
        out[..., ch] = np.interp(e, ts, cs[:, ch])
    out[..., 3] = np.array(mask_img, dtype=np.float32) / 255.0 * 255.0
    return Image.fromarray(np.clip(out, 0, 255).astype(np.uint8), "RGBA")


def draw_icon():
    random.seed(20261221)
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # --- 果柄（在果实后面）---
    stem_layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    sd = ImageDraw.Draw(stem_layer)
    stem_pts = [((509, 158), (512, 78)), ((512, 78), (522, 58))]
    for (a, b) in stem_pts:
        sd.line([(a[0] * SS, a[1] * SS), (b[0] * SS, b[1] * SS)], fill=(116, 102, 62, 255), width=int(30 * SS))
    for cx, cy, r in [(509, 158, 15), (522, 58, 15)]:
        sd.ellipse([(cx - r) * SS, (cy - r) * SS, (cx + r) * SS, (cy + r) * SS], fill=(116, 102, 62, 255))
    # 果柄左侧高光
    sd.line([(505 * SS, 146 * SS), (509 * SS, 76 * SS)], fill=(146, 132, 82, 255), width=int(7 * SS))
    canvas.alpha_composite(stem_layer)

    # --- 果皮（深紫）---
    outer_pts = scaled(fig_outline(1.0), SS)
    skin_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(skin_mask).polygon(outer_pts, fill=255)
    # 果皮基础渐变：上略亮下略暗
    yy, xx = np.mgrid[0:S, 0:S].astype(np.float32) / SS
    g = np.clip((yy - 136) / (950 - 136), 0, 1)
    top_c = np.array([112, 50, 114], dtype=np.float32)
    bot_c = np.array([62, 24, 66], dtype=np.float32)
    skin_rgb = top_c[None, None, :] * (1 - g[..., None]) + bot_c[None, None, :] * g[..., None]
    # 左上高光
    hd = np.sqrt((xx - 430) ** 2 + (yy - 420) ** 2) / 420.0
    hl = np.clip(1 - hd, 0, 1)[..., None] ** 2
    skin_rgb = skin_rgb + hl * np.array([38, 26, 34], dtype=np.float32)
    skin_arr = np.dstack([np.clip(skin_rgb, 0, 255).astype(np.uint8), np.array(skin_mask)])
    canvas.alpha_composite(Image.fromarray(skin_arr, "RGBA"))

    # 果皮外缘细亮边
    rim_layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(rim_layer).line(outer_pts + [outer_pts[0]], fill=(150, 88, 148, 150), width=int(5 * SS), joint="curve")
    # 只保留在果皮内
    rim_arr = np.array(rim_layer)
    rim_arr[..., 3] = (rim_arr[..., 3].astype(np.float32) * (np.array(skin_mask) / 255.0)).astype(np.uint8)
    canvas.alpha_composite(Image.fromarray(rim_arr, "RGBA"))

    # --- 切面（内层果肉）---
    inner_pts = scaled(fig_outline(0.875, center=(512, 660)), SS)
    inner_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(inner_mask).polygon(inner_pts, fill=255)
    # 内层底色（边缘乳白/浅粉）
    flesh_base = Image.new("RGBA", (S, S), (252, 238, 229, 255))
    base_arr = np.array(flesh_base)
    base_arr[..., 3] = np.array(inner_mask)
    canvas.alpha_composite(Image.fromarray(base_arr, "RGBA"))
    # 中心红瓤渐变（椭圆）
    stops = [
        (0.00, (122, 20, 46)),
        (0.38, (160, 32, 62)),
        (0.62, (199, 68, 92)),
        (0.80, (231, 136, 144)),
        (0.92, (246, 200, 196)),
        (1.00, (252, 236, 226)),
    ]
    flesh = radial_fill(S, (512 * SS, 676 * SS), 280 * SS, 286 * SS, stops, inner_mask)
    canvas.alpha_composite(flesh)

    # 内层切面边缘轻微暗线，增强层次
    edge = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(edge).line(inner_pts + [inner_pts[0]], fill=(96, 36, 56, 70), width=int(4 * SS), joint="curve")
    edge_arr = np.array(edge)
    edge_arr[..., 3] = (edge_arr[..., 3].astype(np.float32) * (np.array(inner_mask) / 255.0)).astype(np.uint8)
    canvas.alpha_composite(Image.fromarray(edge_arr, "RGBA"))

    # --- 籽粒 ---
    seed_layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    dd = ImageDraw.Draw(seed_layer)
    cx, cy = 512, 676
    rx, ry = 280, 286
    placed = []
    attempts = 0
    target = 165
    while len(placed) < target and attempts < 20000:
        attempts += 1
        # 红瓤区域内的随机点（e < 0.66）
        ang = random.uniform(0, math.tau)
        rad = math.sqrt(random.uniform(0, 1)) * 0.66
        x = cx + math.cos(ang) * rx * rad
        y = cy + math.sin(ang) * ry * rad
        if any((x - px) ** 2 + (y - py) ** 2 < 20.5**2 for px, py in placed):
            continue
        placed.append((x, y))
    for i, (x, y) in enumerate(placed):
        dist = math.hypot((x - cx) / rx, (y - cy) / ry)
        base_r = random.uniform(5.0, 8.0) * (1.0 - dist * 0.30)
        angle = math.atan2(y - cy, x - cx) + random.uniform(-0.45, 0.45)
        elong = 1.22
        w, h = base_r * elong, base_r
        # 籽粒颜色：金黄到奶油色
        choice = random.random()
        if choice < 0.55:
            col = (242, 212, 138, 255)
        elif choice < 0.85:
            col = (250, 230, 176, 255)
        else:
            col = (226, 188, 110, 255)
        # 旋转椭圆
        seed = Image.new("RGBA", (int(w * 2 * SS) + 4, int(h * 2 * SS) + 4), (0, 0, 0, 0))
        sdraw = ImageDraw.Draw(seed)
        sw, sh = seed.size
        sdraw.ellipse([2, 2, sw - 3, sh - 3], fill=col)
        seed = seed.rotate(-math.degrees(angle), resample=Image.BICUBIC, expand=True)
        px = int(x * SS - seed.size[0] / 2)
        py = int(y * SS - seed.size[1] / 2)
        seed_layer.alpha_composite(seed, (max(0, px), max(0, py)))
        # 小高光
        hx = x * SS + random.uniform(-1.5, 1.5) * SS
        hy = y * SS - base_r * 0.35 * SS
        dd.ellipse([hx - 1.4 * SS, hy - 1.0 * SS, hx + 1.4 * SS, hy + 1.0 * SS], fill=(255, 248, 220, 190))
    # 籽粒只在切面内
    seed_arr = np.array(seed_layer)
    seed_arr[..., 3] = (seed_arr[..., 3].astype(np.float32) * (np.array(inner_mask) / 255.0)).astype(np.uint8)
    canvas.alpha_composite(Image.fromarray(seed_arr, "RGBA"))

    # 轻微整体柔化后再缩小，让边缘更顺滑
    out = canvas.resize((BASE, BASE), Image.LANCZOS)
    return out


def main():
    icon = draw_icon()
    VENDOR.mkdir(parents=True, exist_ok=True)
    png_path = VENDOR / "AppIcon.png"
    icon.save(png_path)

    with tempfile.TemporaryDirectory() as tmp:
        iconset = Path(tmp) / "AppIcon.iconset"
        iconset.mkdir()
        for name, px in [
            ("icon_16x16.png", 16),
            ("icon_16x16@2x.png", 32),
            ("icon_32x32.png", 32),
            ("icon_32x32@2x.png", 64),
            ("icon_128x128.png", 128),
            ("icon_128x128@2x.png", 256),
            ("icon_256x256.png", 256),
            ("icon_256x256@2x.png", 512),
            ("icon_512x512.png", 512),
            ("icon_512x512@2x.png", 1024),
        ]:
            icon.resize((px, px), Image.LANCZOS).save(iconset / name)
        icns_path = VENDOR / "AppIcon.icns"
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(icns_path)], check=True)
    print(f"生成完成: {png_path} / {VENDOR / 'AppIcon.icns'}")


if __name__ == "__main__":
    main()
