#!/usr/bin/env python3
"""生成 GerbeeTranslate 的 GT 图标（AppIcon 全尺寸 + 菜单栏模板图标）。

设计：G 的顶部圆弧在 270° 处不断开，直接水平延伸成为 T 的横梁；
G 的中横杠指向 T 的竖笔。三者笔画等宽，构成连字。
所有图形均为几何构造，不使用任何字体文件。
"""
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

SS = 4                      # 超采样倍数
SIZE = 1024
BIG = SIZE * SS

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ICONSET = os.path.join(ROOT, "GerbeeTranslate/Resources/Assets.xcassets/AppIcon.appiconset")
MENUBAR = os.path.join(ROOT, "GerbeeTranslate/Resources/Assets.xcassets/MenuBarIcon.imageset")


def lerp(a, b, t):
    return a + (b - a) * t


def mix(c1, c2, t):
    return tuple(int(round(lerp(c1[i], c2[i], t))) for i in range(3))


def diagonal_gradient(size, stops):
    """沿左上→右下方向的多段渐变。stops: [(pos, (r,g,b)), ...]"""
    img = Image.new("RGB", (size, size))
    px = img.load()
    denom = 2.0 * (size - 1)
    # 预计算对角线位置表，避免逐像素重复计算
    table = []
    for i in range(2 * size - 1):
        t = i / denom
        c = stops[-1][1]
        for j in range(len(stops) - 1):
            p0, c0 = stops[j]
            p1, c1 = stops[j + 1]
            if p0 <= t <= p1:
                c = mix(c0, c1, (t - p0) / (p1 - p0))
                break
        table.append(c)
    for y in range(size):
        for x in range(size):
            px[x, y] = table[x + y]
    return img


def squircle_mask(size, radius_ratio=0.2237):
    """macOS 连续曲率圆角矩形（超椭圆近似）。"""
    r = int(size * radius_ratio)
    mask = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(mask)
    # 用超椭圆 |x/a|^n + |y/a|^n = 1 近似 Apple 的连续圆角
    n = 5.0
    a = size / 2.0
    c = size / 2.0
    pts = []
    steps = 1440
    for i in range(steps):
        th = 2 * math.pi * i / steps
        ct, st = math.cos(th), math.sin(th)
        x = c + a * (abs(ct) ** (2.0 / n)) * (1 if ct >= 0 else -1)
        y = c + a * (abs(st) ** (2.0 / n)) * (1 if st >= 0 else -1)
        pts.append((x, y))
    d.polygon(pts, fill=255)
    return mask


def glyph_mask(size):
    """GT 连字蒙版（白=字母）。所有坐标按 1024 画布定义后按比例放大。"""
    k = size / 1024.0
    m = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(m)

    W = 96          # 笔画宽度
    R = 250         # G 外半径
    cx, cy = 390, 512
    xs = 755        # T 竖笔中心
    xb = 875        # T 横梁右端

    def P(v):
        return v * k

    # 1) G 的圆弧：θ 从 11°（右中偏下）顺时针经底、左到 270°（正上）
    a0, a1 = 11, 270
    d.pieslice([P(cx - R), P(cy - R), P(cx + R), P(cy + R)], a0, a1, fill=255)
    ri = R - W
    d.pieslice([P(cx - ri), P(cy - ri), P(cx + ri), P(cy + ri)], a0, a1, fill=0)

    # 2) G 的中横杠：从圆心指向右侧外缘
    d.rectangle([P(cx), P(cy - W / 2), P(cx + R), P(cy + W / 2)], fill=255)

    # 3) T 的横梁：自 G 顶部圆弧 270° 处水平向右延伸
    d.rectangle([P(cx), P(cy - R), P(xb), P(cy - R + W)], fill=255)

    # 4) T 的竖笔
    d.rectangle([P(xs - W / 2), P(cy - R), P(xs + W / 2), P(cy + R)], fill=255)

    return m


def build_icon(size, with_background=True):
    S = size * SS
    glyph = glyph_mask(S)

    if not with_background:
        # 菜单栏模板图标：纯黑 + alpha
        out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
        out.putalpha(glyph)
        return out.resize((size, size), Image.LANCZOS)

    # 背景：深蓝 → 钴蓝 → 紫色 对角渐变
    stops = [
        (0.00, (14, 24, 78)),     # 深蓝
        (0.45, (33, 68, 196)),    # 钴蓝
        (1.00, (124, 58, 214)),   # 紫
    ]
    bg = diagonal_gradient(S, stops)

    # 顶部柔和高光，增加立体感
    glow = Image.new("L", (S, S), 0)
    gd = ImageDraw.Draw(glow)
    gd.ellipse([S * 0.10, -S * 0.55, S * 0.90, S * 0.42], fill=70)
    glow = glow.filter(ImageFilter.GaussianBlur(S * 0.09))
    bg = Image.composite(Image.new("RGB", (S, S), (255, 255, 255)), bg, glow.point(lambda v: v))

    # 字母：白色 → 极浅薰衣草竖向渐变
    letter = diagonal_gradient(S, [(0.0, (255, 255, 255)), (1.0, (226, 226, 255))])
    icon = Image.composite(letter, bg, glyph)

    # 字母投影，增强层次
    shadow = glyph.filter(ImageFilter.GaussianBlur(S * 0.012)).point(lambda v: int(v * 0.45))
    shadowed = Image.new("RGB", (S, S))
    shadowed.paste((8, 12, 48), (0, int(S * 0.006)), shadow)
    icon = Image.alpha_composite(shadowed.convert("RGBA"), icon.convert("RGBA")).convert("RGB")

    # 内描边（1px 亮边），让图标在深色/浅色壁纸上都有边界
    sq = squircle_mask(S)
    edge = sq.filter(ImageFilter.GaussianBlur(S * 0.0035))
    inner = Image.new("L", (S, S), 0)
    inner.paste(255, (0, 0), sq)
    inner = inner.filter(ImageFilter.GaussianBlur(S * 0.004))
    rim = Image.new("L", (S, S), 0)
    rim.paste(255, (0, 0), sq)
    rim = Image.composite(rim, Image.new("L", (S, S), 0), inner)
    rim = rim.filter(ImageFilter.GaussianBlur(S * 0.002))
    icon = Image.composite(Image.new("RGB", (S, S), (150, 170, 255)), icon,
                           rim.point(lambda v: int(v * 0.55)))

    out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    out.paste(icon, (0, 0), sq)
    return out.resize((size, size), Image.LANCZOS)


def write_iconset():
    os.makedirs(ICONSET, exist_ok=True)
    # macOS AppIcon 规格：16/32/128/256/512 @1x 与 @2x
    specs = []
    for base in (16, 32, 128, 256, 512):
        specs.append((base, 1))
        specs.append((base, 2))
    master = build_icon(1024)
    master.save(os.path.join(ICONSET, "icon_1024.png"))
    for base, scale in specs:
        px = base * scale
        img = master if px == 1024 else master.resize((px, px), Image.LANCZOS)
        name = f"icon_{base}x{base}{'@2x' if scale == 2 else ''}.png"
        img.save(os.path.join(ICONSET, name))

    images = []
    for base, scale in specs:
        name = f"icon_{base}x{base}{'@2x' if scale == 2 else ''}.png"
        images.append({
            "size": f"{base}x{base}",
            "idiom": "mac",
            "filename": name,
            "scale": f"{scale}x",
        })
    import json
    with open(os.path.join(ICONSET, "Contents.json"), "w", encoding="utf-8") as f:
        json.dump({"images": images, "info": {"version": 1, "author": "gerbee"}}, f, indent=2)
    print("AppIcon:", len(specs) + 1, "files")


def write_menubar():
    os.makedirs(MENUBAR, exist_ok=True)
    for px, name in ((18, "menubar_18.png"), (36, "menubar_18@2x.png"),
                     (22, "menubar_22.png"), (44, "menubar_22@2x.png")):
        build_icon(px, with_background=False).save(os.path.join(MENUBAR, name))
    import json
    with open(os.path.join(MENUBAR, "Contents.json"), "w", encoding="utf-8") as f:
        json.dump({
            "images": [
                {"idiom": "mac", "filename": "menubar_18.png", "scale": "1x"},
                {"idiom": "mac", "filename": "menubar_18@2x.png", "scale": "2x"},
                {"idiom": "mac", "filename": "menubar_22.png", "scale": "1x"},
                {"idiom": "mac", "filename": "menubar_22@2x.png", "scale": "2x"},
            ],
            "info": {"version": 1, "author": "gerbee"},
            "properties": {"template-rendering-intent": "template"},
        }, f, indent=2)
    print("MenuBarIcon: 4 files")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "preview":
        build_icon(1024).save(os.path.join(ROOT, "Docs/icon_preview_1024.png"))
        print("preview saved")
    else:
        write_iconset()
        write_menubar()
