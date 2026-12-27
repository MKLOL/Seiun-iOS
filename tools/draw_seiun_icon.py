#!/usr/bin/env python3
"""Draw Seiun from an empty canvas. Python 3 and Pillow are the only requirements.

    python3 -m pip install Pillow
    python3 draw_seiun_icon.py build/seiun-icon --design orbit
    python3 draw_seiun_icon.py build/book-icon --design book

Outputs are opaque and square. The operating system supplies the corner mask.
No image inputs, fonts, external renderers, network calls or image models.
"""

import argparse
import math
import random
from pathlib import Path

from PIL import Image, ImageColor, ImageDraw

# Coordinates use a 1024-unit grid. The large master keeps the contours
# smooth when exported to all of the smaller display sizes.
S = 3
SIZE = S * 1024
INK = "#101944"
PAPER = "#fff5db"
GOLD = "#ffc04e"
PEACH = "#d95a35"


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


def gradient(stops):
    strip = Image.new("RGB", (1, SIZE))
    for (a, low), (b, high) in zip(stops, stops[1:]):
        c0, c1 = ImageColor.getrgb(low), ImageColor.getrgb(high)
        for i in range(round(a * SIZE), round(b * SIZE)):
            f = (i / SIZE - a) / (b - a)
            color = tuple(round(u + (v - u) * f) for u, v in zip(c0, c1))
            strip.putpixel((0, i), color)
    return strip.resize((SIZE, SIZE))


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


def kanji(image, char, x, y, width, height, color=INK, slant=0):
    # Block lettering on a 100 unit em. Each gap stays open in a small icon.
    def warp(u, v):
        return x + width * u / 100, y + height * v / 100 + slant * (u - 50) / 100

    d = Drawing(image, warp)

    def line(w, *p):
        d.stroke(color, w * height / 100, *p)

    if char == "星":
        # 日
        line(8.8, (17, 34), (17, 5), (83, 5), (83, 34), (17, 34))
        line(10, (17, 6), (17, 33))
        line(10, (83, 6), (83, 33))
        line(7, (18, 19.5), (82, 19.5))
        # 生
        line(10.5, (24, 49), (21, 57, 16, 63, 8, 69))
        line(9, (22, 56), (89, 56))
        line(8.5, (25, 74), (84, 74))
        line(11, (52, 49), (52, 92))
        line(10, (7, 93), (94, 93))
    elif char == "雲":
        line(8, (15, 5), (85, 5))
        line(9.3, (8, 38), (8, 20), (92, 20), (92, 38))
        line(10, (50, 7), (50, 46))
        for start in [22, 64]:
            for row in [32, 44]:
                line(6.8, (start, row), (start + 14, row))
        line(8, (16, 58), (84, 58))
        line(8.5, (6, 72), (94, 72))
        line(9.6, (40, 73), (27, 93))
        line(9.3, (13, 94), (38, 94, 66, 92, 84, 90))
        line(9.6, (76, 84), (83, 87, 87, 91, 90, 96))


def kana(image, char, x, y, size, color=PEACH, slant=0):
    def warp(u, v):
        return x + size * u / 100, y + size * v / 100 + slant * (u - 50) / 100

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


def title(image, x, y, w, h, ruby_size, gap, ink=INK, accent=PEACH, slant=0):
    for i, (char, readings) in enumerate([("星", "せい"), ("雲", "うん")]):
        u = x + i * (w + gap)
        dy = slant if not i else -slant
        kanji(image, char, u, y, w, h, ink, dy)
        for j, reading in enumerate(readings):
            offset = (j - 0.5) * 1.39 * ruby_size
            kana(
                image,
                reading,
                u + w / 2 + offset - ruby_size / 2,
                y - ruby_size - 20 + dy * offset / w,
                ruby_size,
                accent,
                dy * ruby_size / w,
            )


def sky(colors):
    img = gradient(colors)
    d = Drawing(img)
    rng = random.Random(728)
    for _ in range(105):
        x, y = rng.randint(25, 999), rng.randint(20, 1004)
        if math.hypot(x - 512, y - 512) > 390:
            d.circle(
                x, y, rng.choice([1.3, 1.7, 2, 2.6]), rng.choice(["#697ed6", "#839fff", "#b9caff"])
            )
    return img


def orbit():
    img = sky([(0, "#10133e"), (0.48, "#253384"), (1, "#4b45b0")])
    d = Drawing(img)
    for x, y, r in [
        (103, 367, 24),
        (335, 117, 22),
        (151, 194, 48),
        (719, 910, 27),
        (924, 619, 31),
        (858, 794, 49),
        (88, 831, 19),
        (583, 87, 11),
    ]:
        d.star(x, y, r, GOLD if r > 25 else PAPER)
    for x, y, r in [
        (209, 137, 7),
        (82, 459, 8),
        (925, 194, 8),
        (737, 84, 6),
        (922, 742, 8),
        (806, 854, 7),
        (484, 927, 9),
        (377, 911, 5),
        (117, 775, 5),
    ]:
        d.circle(x, y, r, PAPER)

    # A tilted orbital ribbon circles the speech balloon.
    def ellipse(rx, ry, angle, start, stop):
        c, s = math.cos(angle), math.sin(angle)

        def pt(a):
            x, y = rx * math.cos(a), ry * math.sin(a)
            return 512 + x * c - y * s, 511 + x * s + y * c

        return [pt(start + (stop - start) * i / 300) for i in range(301)]

    # The full ellipse is painted first. Save just the near half to pass
    # in front of the bubble. That keeps every band continuous at the ends.
    sky_only = img.copy()
    for rx, ry, col in [
        (499, 252, INK),
        (487, 240, "#f78c42"),
        (487, 230, GOLD),
        (464, 214, "#fff1b0"),
        (448, 207, GOLD),
        (422, 194, INK),
    ]:
        d.fill(col, *ellipse(rx, ry, -0.35, 0, 2 * math.pi))
    inside = Image.new("L", img.size)
    Drawing(inside).fill(255, *ellipse(409, 182, -0.35, 0, 2 * math.pi))
    img.paste(sky_only, mask=inside)
    ring = img.copy()
    near = Image.new("L", img.size)
    Drawing(near).fill(255, *ellipse(499, 252, -0.35, 0, math.pi))
    near.paste(0, mask=inside)
    # The rear of the ring disappears behind a cream speech bubble.
    d.circle(512, 501, 345, INK)
    d.fill(INK, (310, 737), (305, 815, 275, 867, 241, 902), (365, 896, 461, 848, 522, 790))
    d.circle(512, 501, 330, "#f1ba6b")
    d.circle(512, 491, 326, PAPER)
    d.fill("#f1ba6b", (322, 742), (316, 810, 308, 837, 274, 883), (365, 873, 445, 840, 505, 777))
    d.fill(PAPER, (331, 694), (343, 761, 324, 814, 290, 861), (371, 850, 452, 802, 502, 750))
    title(img, 251, 364, 234, 208, 78, 43)
    img.paste(ring, mask=near)
    d.star(786, 221, 124, INK, 0.84)
    d.star(786, 221, 98, GOLD, 0.84)
    d.star(786, 221, 49, "#fff5ce", 0.84)
    d.star(220, 730, 48, PAPER)
    d.star(690, 157, 23, PAPER)
    return img


def book():
    img = sky([(0, "#121832"), (0.48, "#1f3576"), (1, "#3958be")])
    d = Drawing(img)
    for x, y, r in [
        (100, 251, 17),
        (267, 158, 36),
        (363, 192, 15),
        (827, 184, 20),
        (890, 266, 39),
        (135, 830, 34),
        (874, 837, 26),
        (723, 920, 17),
    ]:
        d.star(x, y, r, GOLD if r > 22 else PAPER)
    for x, y, r in [
        (172, 175, 7),
        (205, 289, 8),
        (554, 115, 9),
        (792, 256, 7),
        (929, 848, 7),
        (241, 888, 9),
        (376, 924, 5),
        (801, 891, 7),
        (76, 324, 5),
    ]:
        d.circle(x, y, r, PAPER)
    # A shooting star from the gutter.
    d.fill("#ff9344", (506, 441), (476, 278, 606, 189, 704, 181), (627, 211, 581, 289, 534, 441))
    d.fill("#ffdc6d", (512, 421), (503, 323, 536, 210, 693, 182), (568, 246, 544, 328, 523, 427))
    d.fill("#6fa4ff", (534, 441), (563, 332, 617, 303, 656, 305), (611, 319, 589, 345, 560, 433))
    d.fill("#809eff", (485, 413), (474, 307, 424, 253, 306, 233), (399, 243, 495, 263, 509, 363))
    d.star(678, 184, 113, GOLD, 0.9)
    d.star(678, 184, 57, "#fff6ce", 0.9)
    d.star(464, 191, 44, PAPER)
    # Book in three paper layers with a coloured cover visible at the edges.
    for side in [-1, 1]:
        g = Drawing(img, lambda x, y: (512 + side * x, y))
        g.fill(
            INK, (-1, 430), (264, 371), (452, 393), (452, 803), (276, 755, 133, 788, 37, 854), (-1, 854)
        )
        g.fill(
            "#f39947",
            (-1, 440),
            (264, 370),
            (439, 397),
            (439, 782),
            (276, 747, 133, 773, 37, 840),
            (-1, 840),
        )
        g.fill(INK, (0, 409), (167, 334, 291, 344, 423, 370), (423, 753), (293, 730, 151, 741, 0, 831))
        g.fill(
            "#ffd280",
            (0, 417),
            (167, 334, 291, 344, 413, 377),
            (413, 740),
            (293, 717, 151, 726, 0, 816),
        )
        g.fill(
            INK, (-2, 395), (127, 307, 247, 286, 401, 329), (401, 721), (260, 700, 109, 722, -2, 816)
        )
        g.fill(
            PAPER, (9, 402), (121, 325, 243, 300, 388, 339), (388, 706), (245, 685, 111, 711, 9, 793)
        )
    d.fill(INK, (506, 795), (518, 795), (518, 825), (512, 832), (506, 825))
    d.fill("#ff7551", (738, 713), (796, 709), (796, 848), (766, 825), (738, 853))
    title(img, 166, 456, 287, 238, 75, 118, slant=38)
    return img


DESIGNS = {"orbit": orbit, "book": book}


def save_square(img, path, size):
    path.parent.mkdir(parents=True, exist_ok=True)
    if img.size != (size, size):
        img = img.resize((size, size), Image.Resampling.LANCZOS)
    img.save(path, format="PNG")


def export(design, out):
    master = DESIGNS[design]()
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
    parser = argparse.ArgumentParser(description="Draw the Seiun app icon with Python and Pillow.")
    parser.add_argument("out", type=Path, help="Output directory for the master and both asset sets")
    parser.add_argument("--design", choices=DESIGNS, default="orbit")
    args = parser.parse_args()
    export(args.design, args.out)
