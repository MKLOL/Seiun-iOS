#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.24", "Pillow>=10"]
# ///
"""Draw Seiun (星雲) entirely in Python. No image inputs, fonts or project files.

    python3 -m pip install numpy Pillow
    python3 draw_seiun_icon.py

Or with uv: uv run draw_seiun_icon.py
Pass an optional output folder to change the default, Seiun-Icon.
"""

import argparse
import math
import random
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageChops

# The pen uses a 1024-unit grid at triple resolution for smooth edges.
S = 3
SIZE = S * 1024
INK = "#050f2b"
PAPER = "#fff4e2"
BRONZE = "#94531d"
SEED = 8231  # Change this for a different field of clouds and stars.


def noise(rng, shape, cells, falloff, levels):
    """Smooth value noise with finer and finer detail in successive octaves."""
    out = np.zeros((shape, shape), dtype=np.float32)
    for level in range(levels):
        n = cells * 2**level
        grid = rng.standard_normal((n, n), dtype=np.float32)
        resized = Image.fromarray(grid).resize((shape, shape), Image.Resampling.BICUBIC)
        out += np.asarray(resized) * falloff**level
    return out


def nebula():
    """Twisted filaments of gas seen through patches of dark dust."""
    rng = np.random.default_rng(SEED)
    side = 1536
    axis = (np.arange(side, dtype=np.float32) + 0.5) * (1024 / side) - 512
    along = (axis - axis[:, None]) * 0.707107
    across = (axis + axis[:, None]) * 0.707107

    def bell(x, radius):
        return np.exp(-0.5 * (x / radius) ** 2)

    def cloud(scale, decay=0.63, octaves=7):
        return noise(rng, side, scale, decay, octaves)

    # Displace the fine structure with a broad current. A remapped noise
    # field makes the small knots follow the flow of the larger clouds.
    curls = cloud(9)
    swirls = cloud(12)
    grid = np.arange(side, dtype=np.float32)
    u = np.int32(grid + curls * 34) % side
    v = np.int32(grid[:, None] + swirls * 27) % side
    folds = cloud(10, 0.6)[v, u]
    dust = cloud(55, 0.69, 5)
    mist = cloud(20, 0.71)
    x = across - 0.042 * along + 2 + 16 * np.sin(0.022 * along)
    w = x + 21 * curls + 10 * folds + 3 * dust
    halo = bell(w, 126)
    knots = bell(along - 496, 70) + bell(along + 475, 73)
    dark = 1 - 0.72 * bell(w - 57 + 17 * swirls, 16)
    density = np.maximum(0.08, 1 + 0.19 * folds + 0.22 * mist + 0.13 * dust)
    blue = (
        0.25 * halo
        + 0.31 * bell(w, 51)
        + 0.22 * bell(w + swirls * 14 + 106, 27)
        + 0.21 * bell(w - 97 - 10 * folds, 29)
    )
    blue *= density * dark
    purple = (0.19 + 1.01 * knots) * bell(w + 9 * folds, 36) * np.clip(0.83 + 0.18 * mist, 0, 1.5)
    purple += 0.46 * bell(w - 69 + swirls * 11, 19) * density * knots
    filament = bell(w + 12 * swirls + 6 * folds, 9)
    light = knots * (0.49 * filament + 0.34 * bell(w, 19)) * density
    light += 0.12 * halo * np.maximum(0, dust)
    channels = []
    for dark_sky, gas, violet, hot in [(2, 17, 113, 103), (9, 92, 32, 129), (30, 216, 124, 92)]:
        color = dark_sky + gas * blue + violet * purple + hot * light
        color += 0.58 * rng.standard_normal(color.shape, dtype=np.float32)
        channels.append(np.clip(color, 0, 255).astype("uint8"))
    return Image.fromarray(np.stack(channels, axis=2)).resize((SIZE, SIZE), Image.Resampling.BICUBIC)


def curve(points):
    """A pair is a vertex. Six numbers give two controls and a cubic endpoint."""
    out = []
    for point in points:
        if len(point) == 2:
            out.append(point)
        else:
            x0, y0 = out[-1]
            x1, y1, x2, y2, x3, y3 = point
            for i in range(1, 49):
                t = i / 48
                s = 1 - t
                out.append(
                    (
                        s**3 * x0 + 3 * s * s * t * x1 + 3 * t * t * s * x2 + t**3 * x3,
                        s**3 * y0 + 3 * s * s * t * y1 + 3 * t * t * s * y2 + t**3 * y3,
                    )
                )
    return out


class Drawing:
    def __init__(self, image, warp=lambda x, y: (x, y)):
        self.pen = ImageDraw.Draw(image)
        self.warp = warp

    def pt(self, x, y):
        u, v = self.warp(x, y)
        return round(S * u), round(S * v)

    def circle(self, x, y, r, color):
        self.pen.ellipse([self.pt(x - r, y - r), self.pt(x + r, y + r)], fill=color)

    def fill(self, color, *points):
        self.pen.polygon([self.pt(x, y) for x, y in curve(points)], fill=color)

    def stroke(self, color, weight, *points):
        xy = [self.pt(x, y) for x, y in curve(points)]
        self.pen.line(xy, fill=color, width=round(S * weight), joint="curve")
        r = S * weight / 2
        for x, y in [xy[0], xy[-1]]:
            self.pen.ellipse((x - r, y - r, x + r, y + r), fill=color)

    def star(self, x, y, r, color, ratio=0.77):
        # Four concave sides, with long vertical tips.
        a = r * ratio
        self.fill(
            color,
            (x, y - r),
            (x + 0.16 * a, y - 0.23 * r, x + 0.22 * a, y - 0.14 * r, x + a, y),
            (x + 0.22 * a, y + 0.14 * r, x + 0.16 * a, y + 0.23 * r, x, y + r),
            (x - 0.16 * a, y + 0.23 * r, x - 0.22 * a, y + 0.14 * r, x - a, y),
            (x - 0.22 * a, y - 0.14 * r, x - 0.16 * a, y - 0.23 * r, x, y - r),
        )


def kana(image, char, x, y, size, color=BRONZE):
    def warp(u, v):
        return x + size * u / 100, y + size * v / 100

    d = Drawing(image, warp)

    def line(*p):
        d.stroke(color, 0.119 * size, *p)

    if char == "せ":
        line((6, 43), (30, 40, 66, 33, 95, 32))
        line((69, 10), (70, 31, 70, 48, 66, 57), (64, 63, 58, 61, 51, 58))
        line((28, 17), (29, 63), (29, 84, 41, 88, 80, 83))
    elif char == "い":
        line((15, 20), (12, 56, 21, 79, 33, 81), (37, 81, 42, 72, 47, 62))
        line((69, 26), (79, 34, 86, 48, 88, 66))
    elif char == "う":
        line((35, 10), (45, 12, 57, 14, 67, 15))
        line((18, 42), (39, 35, 74, 21, 76, 51), (78, 69, 61, 84, 37, 90))
    elif char == "ん":
        line(
            (47, 11),
            (31, 43),
            (18, 70),
            (13, 86),
            (22, 64, 37, 48, 47, 50),
            (61, 51, 49, 86, 67, 85),
            (77, 84, 84, 73, 89, 59),
        )


def lettering(img):
    """Vertical Mincho lettering. Each of the two kanji has its own local grid."""

    def bar(pen, left, y, right, height=14, tip=20):
        # The triangular terminal is a little taller on a long pen stroke.
        k = right - tip * 1.24
        pen.fill(
            INK,
            (left, y - 2),
            (left + 12, y, left + 26, y, left + 44, y),
            (k - tip * 0.72, y),
            (k - 4, y - tip + 3),
            (k - 1, y - tip - 1, k + 3, y - tip - 1, k + 7, y - tip + 2),
            (right - 1, y + height - 6),
            (right + 4, y + height, right, y + height, right - 8, y + height),
            (left + 43, y + height),
            (left + 20, y + height, left + 17, y + height + 1, left + 8, y + height + 3),
        )

    # 星 = 日 over 生.
    a = Drawing(img, lambda x, y: (338 + x, 213 + y * 0.979))
    a.fill(
        INK,
        (50, 0),
        (88, 12),
        (209, 12),
        (224, 0),
        (231, -5, 234, -2, 242, 3),
        (260, 17),
        (267, 22, 265, 27, 252, 32),
        (252, 98),
        (252, 106, 219, 109, 215, 103),
        (215, 26),
        (85, 26),
        (85, 97),
        (85, 106, 53, 110, 51, 103),
        (53, 36, 54, 23, 50, 0),
    )
    a.fill(INK, (75, 49), (230, 49), (230, 62), (75, 62))
    a.fill(INK, (75, 85), (230, 85), (230, 98), (75, 98))
    a.fill(
        INK,
        (65, 111),
        (111, 125),
        (117, 128, 114, 132, 99, 135),
        (77, 169, 47, 193, 7, 209),
        (5, 206),
        (36, 175, 53, 148, 65, 111),
    )
    bar(a, 61, 145, 279, 14, 21)
    bar(a, 62, 191, 261, 14, 20)
    a.fill(
        INK,
        (130, 106),
        (179, 113),
        (190, 117, 181, 124, 172, 127),
        (172, 245),
        (134, 245),
        (134, 158),
        (134, 129, 134, 120, 130, 106),
    )
    bar(a, 4, 238, 298, 16, 25)

    # 雲 = 雨 over 云. Four short strokes flank the downstroke of 雨.
    b = Drawing(img, lambda x, y: (337 + x, 495 + y))
    bar(b, 36, 9, 247, 14, 19)
    b.fill(
        INK,
        (35, 31),
        (41, 30),
        (56, 75, 35, 111, 12, 98),
        (-2, 92, -3, 74, 14, 65),
        (27, 57, 33, 49, 35, 31),
    )
    b.fill(
        INK,
        (37, 47),
        (239, 47),
        (254, 34),
        (259, 29, 263, 33, 268, 36),
        (296, 57),
        (303, 65, 298, 68, 286, 69),
        (262, 80, 246, 91, 247, 96),
        (242, 94),
        (247, 60),
        (37, 60),
    )
    b.fill(INK, (131, 20), (167, 20), (167, 119), (167, 129, 134, 131, 131, 126))
    for row in (78, 107):
        for x in (58, 178):
            b.fill(
                INK,
                (x, row - 1),
                (x + 22, row),
                (x + 34, row - 10),
                (x + 38, row - 13, x + 40, row - 12, x + 43, row - 9),
                (x + 52, row + 4),
                (x + 59, row + 11, x + 55, row + 12, x + 51, row + 12),
                (x + 6, row + 12),
            )
    bar(b, 35, 144, 257, 14, 17)
    bar(b, 4, 184, 296, 15, 18)
    b.fill(
        INK,
        (104, 193),
        (160, 196),
        (159, 203, 153, 205, 147, 206),
        (127, 224, 115, 233, 96, 244),
        (77, 243),
    )
    b.fill(
        INK,
        (15, 239),
        (73, 243, 170, 237, 223, 233),
        (229, 245),
        (160, 261, 96, 268, 53, 275),
        (47, 284, 42, 284, 38, 278),
    )
    b.fill(
        INK,
        (184, 210),
        (188, 207),
        (243, 218, 286, 244, 271, 270),
        (263, 284, 239, 285, 233, 267),
        (225, 246, 207, 227, 184, 210),
    )

    for ch, top in zip("せいうん", (267, 367, 536, 637)):
        kana(img, ch, 655, top, 74)


def balloon(img):
    """A single paper-coloured silhouette with a tapered lower-left tail."""

    def mask(inset):
        out = Image.new("L", img.size)
        d = Drawing(out)
        r = 369 - inset
        d.circle(512, 505, r, 255)
        t = inset
        d.fill(
            255,
            (293 + t, 689),
            (295 + t, 803, 265 + 1.5 * t, 878 - t, 202 + 2.35 * t, 935 - 1.47 * t),
            (302 + 0.68 * t, 925 - 0.85 * t, 387, 869 - 1.69 * t, 451, 783 - 2.25 * t),
        )
        return out

    gold = Image.new("RGB", (1, SIZE))
    for y in range(SIZE):
        t = y / SIZE
        gold.putpixel((0, y), (255, int(237 - 53 * t), int(177 - 87 * t)))
    img.paste(gold.resize(img.size), mask=mask(0))
    img.paste(INK, (0, 0, SIZE, SIZE), mask(12))
    img.paste(PAPER, (0, 0, SIZE, SIZE), mask(23))
    lettering(img)


def stars(img):
    """Pinpricks in the gas and a few warm, four-point stars in the dark sky."""
    rng = random.Random(SEED)
    d = Drawing(img)
    for _ in range(2900):
        x, y = rng.uniform(0, 1024), rng.uniform(0, 1024)
        if abs(x + y - 1024) < rng.gauss(133, 65) and math.hypot(x - 512, y - 505) > 369:
            c = rng.choice(("#8aacff", "#92aaf1", "#cacafa", "#efddff", "#90c8ff"))
            d.circle(x, y, 0.14 + 0.95 * rng.random() ** 4, c)
    for _ in range(114):
        x, y = rng.uniform(19, 1005), rng.uniform(19, 1005)
        radius = rng.uniform(0.47, 1.4)
        color = rng.choice(("#608ada", "#5c87db", "#b5ceed"))
        if math.hypot(x - 512, y - 505) > 380:
            d.circle(x, y, radius, color)

    # Each flare is a small RGB light map drawn with Python. Add the
    # colours so that the blue gas still shows through the outer glow.
    def flare(x, y, radius, color):
        extent = math.ceil(radius * S)
        pos = (np.arange(-extent, extent + 1, dtype=np.float32)) / (radius * S)
        a, b = np.abs(pos[None, :]), np.abs(pos[:, None])
        r = np.hypot(a, b)
        glow = 0.4 * np.exp(-5 * r) + 1.35 * np.exp(-12 * r)
        for axis, transverse in [(a, b), (b, a)]:
            glow += (
                1.4
                * np.maximum(0, 1 - axis) ** 1.4
                * np.exp(-transverse / (0.014 + 0.05 * np.exp(-12 * axis)))
            )
        glow += 0.52 * np.maximum(0, 1 - 1.8 * r) * np.exp(-np.abs(a - b) * 145)
        light = np.clip(glow[..., None] * np.array(color, np.float32), 0, 255).astype("uint8")
        box = (x * S - extent, y * S - extent, x * S + extent + 1, y * S + extent + 1)
        img.paste(ImageChops.add(img.crop(box), Image.fromarray(light)), box)
        d.star(x, y, radius * 0.29, "#fff8da", 0.93)

    for x, y, r in [
        (187, 182, 77),
        (295, 116, 24),
        (71, 369, 32),
        (477, 951, 24),
        (830, 828, 65),
        (952, 682, 23),
        (709, 914, 16),
    ]:
        flare(x, y, r, (255, 186, 79))
    for x, y, r in [(910, 150, 28), (815, 125, 12), (923, 248, 11), (136, 839, 25), (98, 728, 11)]:
        flare(x, y, r, (154, 184, 255))
    for x, y, r in [
        (77, 235, 3),
        (95, 113, 4),
        (220, 82, 2.8),
        (212, 241, 2.4),
        (66, 488, 3.2),
        (386, 72, 3.1),
        (502, 96, 4.2),
        (568, 48, 2.6),
        (645, 108, 4.6),
        (698, 73, 2.3),
        (906, 404, 3.4),
        (949, 469, 4.2),
        (966, 569, 3.2),
        (919, 616, 2.2),
        (919, 755, 4.2),
        (754, 881, 4),
        (642, 960, 3.2),
        (561, 923, 2.5),
        (377, 922, 3.4),
        (326, 975, 2.6),
    ]:
        d.circle(x, y, r, "#ffbe61")
        d.circle(x, y, r * 0.70, "#fff3c1")


def draw_icon():
    image = nebula()
    stars(image)
    balloon(image)
    return image


def save_square(img, path, size):
    path.parent.mkdir(parents=True, exist_ok=True)
    if img.size != (size, size):
        img = img.resize((size, size), Image.Resampling.LANCZOS)
    img.save(path, format="PNG")


def export(out):
    master = draw_icon()
    save_square(master, out / "Seiun.png", SIZE)
    catalog = out / "ios/Assets.xcassets"
    save_square(master, catalog / "AppIcon.appiconset/Seiun1024.png", 1024)
    save_square(master, catalog / "SeiunMark.imageset/SeiunMark.png", 240)

    # The existing Android adaptive launcher shows the central 72dp of 108dp.
    # Continue the sky into the outer area so shifting the icon reveals no seam.
    android = out / "android"
    save_square(master, android / "docs/icon-source/seiun.png", 1254)
    pad = SIZE // 4
    full = Image.new("RGB", (SIZE + 2 * pad, SIZE + 2 * pad))
    full.paste(master, (pad, pad))
    for x, u in [(0, 0), (pad + SIZE, SIZE - 1)]:
        side = master.crop((u, 0, u + 1, SIZE)).resize((pad, SIZE))
        full.paste(side, (x, pad))
    for y, v in [(0, pad), (pad + SIZE, pad + SIZE - 1)]:
        strip = full.crop((0, v, full.width, v + 1)).resize((full.width, pad))
        full.paste(strip, (0, y))
    for density, size in [
        ("mdpi", 108),
        ("hdpi", 162),
        ("xhdpi", 216),
        ("xxhdpi", 324),
        ("xxxhdpi", 432),
    ]:
        path = android / f"app/src/main/res/drawable-{density}/ic_launcher_foreground.png"
        save_square(full, path, size)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Draw Seiun’s nebula icon from scratch.")
    parser.add_argument(
        "out",
        nargs="?",
        type=Path,
        default=Path("Seiun-Icon"),
        help="Directory for the master PNG and the iOS and Android assets",
    )
    args = parser.parse_args()
    export(args.out)
    print(f"Saved {args.out / 'Seiun.png'} and the iOS and Android sizes.")
