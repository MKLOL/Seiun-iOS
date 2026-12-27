#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.24", "Pillow>=10", "skia-python>=144.0"]
# ///
"""Draw Seiun (星雲) entirely in Python. No image inputs, fonts or project files.

    python3 -m pip install numpy Pillow skia-python
    python3 draw_seiun_icon.py                   # app assets and scalable SVGs
    python3 draw_seiun_icon.py --svg             # vector files only
    python3 draw_seiun_icon.py --size 8192       # original procedural PNG

The app PNGs are rendered from the SVGs in Python using Skia. Both --svg
and --size work with just Pillow and NumPy. Or use uv run draw_seiun_icon.py.
Pass an optional output folder to change the default, Seiun-Icon.
"""

import argparse
import math
import random
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageChops

# The pen uses a 1024-unit grid at triple resolution for smooth edges.
SIZE = 3 * 1024
INK = "#050f2b"
PAPER = "#fff4e2"
BRONZE = "#94531d"
SEED = 8231  # Change this for a different field of clouds and stars.


def noise(rng, cells, falloff=0.63, levels=7):
    """Seed the same value-noise octaves once, independent of export size."""
    layers = []
    for level in range(levels):
        n = cells * 2**level
        grid = rng.standard_normal((n, n), dtype=np.float32)
        layers.append((Image.fromarray(grid), falloff**level))
    return layers


def nebula(size=SIZE):
    """Render the gas in strips. Keep the original sampling for bundled icons."""
    rng = np.random.default_rng(SEED)
    reference = 1536
    bundled = size <= 2 * reference
    side = reference if bundled else size
    current = noise(rng, 9)
    flow = noise(rng, 12)
    eddies = noise(rng, 10, 0.6)
    dust_field = noise(rng, 55, 0.69, 5)
    mist_field = noise(rng, 20, 0.71)
    grid = np.arange(side, dtype=np.float32)
    axis = (grid + 0.5) * (1024 / side) - 512

    def bell(x, radius):
        return np.exp(-0.5 * (x / radius) ** 2)

    def cloud(layers, start, stop):
        out = np.zeros((stop - start, side), dtype=np.float32)
        for image, weight in layers:
            n = image.width
            box = (0, n * start / side, n, n * stop / side)
            strip = image.resize((side, stop - start), Image.Resampling.BICUBIC, box=box)
            out += np.asarray(strip) * weight
        return out

    def displaced(u, v):
        # Sample each octave directly at the warped coordinates. A fold
        # can reach outside this strip or wrap around to the opposite edge.
        def cubic(a, b, c, d, t):
            # Catmull–Rom interpolation between b and c.
            return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))

        out = np.zeros_like(u)
        u, v = u % 1, v % 1
        for image, weight in eddies:
            # Two replicated edge cells give every pixel a full 4x4 stencil.
            samples = np.pad(np.asarray(image), 2, mode="edge")
            n = image.width
            x, y = u * n + 0.5, v * n + 0.5
            i, j = np.int32(x), np.int32(y)
            tx, ty = x - i.astype("float32"), y - j.astype("float32")
            rows = []
            for dy in range(4):
                offset = (j + dy) * samples.shape[1] + i
                rows.append(cubic(*(samples.take(offset + dx) for dx in range(4)), tx))
            out += cubic(*rows, ty) * weight
        return out

    def render(start, stop):
        rows = grid[start:stop, None]
        along = (axis - axis[start:stop, None]) * 0.707107
        across = (axis + axis[start:stop, None]) * 0.707107
        curls = cloud(current, start, stop)
        swirls = cloud(flow, start, stop)
        if bundled:
            u = np.int32(grid + curls * 34) % side
            v = np.int32(rows + swirls * 27) % side
            folds = cloud(eddies, start, stop)[v, u]
        else:
            # The original offsets were measured on a 1536-pixel grid,
            # where rounding down moved the samples back half a pixel.
            u = (grid + 0.5) / side + (34 * curls - 0.5) / reference
            v = (rows + 0.5) / side + (27 * swirls - 0.5) / reference
            folds = displaced(u, v)
        dust = cloud(dust_field, start, stop)
        mist = cloud(mist_field, start, stop)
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
        return Image.fromarray(np.stack(channels, axis=2))

    if bundled:
        return render(0, side).resize((size, size), Image.Resampling.BICUBIC)
    result = Image.new("RGB", (side, side))
    step = max(1, 512 * 1024 // side)
    for y in range(0, side, step):
        result.paste(render(y, min(y + step, side)), (0, y))
    return result


def curve(points, steps):
    """A pair is a vertex. Six numbers give two controls and a cubic endpoint."""
    out = []
    for point in points:
        if len(point) == 2:
            out.append(point)
        else:
            x0, y0 = out[-1]
            x1, y1, x2, y2, x3, y3 = point
            for i in range(1, steps + 1):
                t = i / steps
                s = 1 - t
                out.append(
                    (
                        s**3 * x0 + 3 * s * s * t * x1 + 3 * t * t * s * x2 + t**3 * x3,
                        s**3 * y0 + 3 * s * s * t * y1 + 3 * t * t * s * y2 + t**3 * y3,
                    )
                )
    return out


class Pen:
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


class RasterPen(Pen):
    def __init__(self, image, warp):
        self.pen = ImageDraw.Draw(image)
        self.scale = image.width / 1024
        self.steps = math.ceil(48 * math.sqrt(image.width / SIZE))
        self.warp = warp

    def pt(self, x, y):
        u, v = self.warp(x, y)
        return round(self.scale * u), round(self.scale * v)

    def circle(self, x, y, r, color):
        self.pen.ellipse([self.pt(x - r, y - r), self.pt(x + r, y + r)], fill=color)

    def fill(self, color, *points):
        self.pen.polygon([self.pt(x, y) for x, y in curve(points, self.steps)], fill=color)

    def stroke(self, color, weight, *points):
        xy = [self.pt(x, y) for x, y in curve(points, self.steps)]
        self.pen.line(xy, fill=color, width=round(self.scale * weight), joint="curve")
        r = self.scale * weight / 2
        for x, y in [xy[0], xy[-1]]:
            self.pen.ellipse((x - r, y - r, x + r, y + r), fill=color)


class SVG:
    """Self-contained SVG. All coordinates are in the original 1024-unit grid."""

    def __init__(self):
        self.defs = []
        self.content = []

    def add(self, element):
        self.content.append(element)

    def gradient(self, name, color, stops):
        self.defs.append(f'<radialGradient id="{name}">')
        for offset, opacity in stops:
            self.defs.append(f'<stop offset="{offset}" stop-color="{color}" stop-opacity="{opacity}"/>')
        self.defs.append("</radialGradient>")

    def save(self, path, overlay=()):
        lines = [
            '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">',
            "<title>Seiun · 星雲（せいうん）</title>",
            "<defs>",
            *self.defs,
            "</defs>",
            *self.content,
            *overlay,
            "</svg>",
            "",
        ]
        path.write_text("\n".join(lines), encoding="utf-8")


def number(value):
    return f"{value:.4f}".rstrip("0").rstrip(".")


class SvgPen(Pen):
    def __init__(self, svg, warp):
        self.svg = svg
        self.warp = warp

    def path(self, points):
        # All lettering transforms are affine. Transform each control point
        # directly to keep the original cubic curves at any magnification.
        commands = []
        for index, point in enumerate(points):
            op = "M" if index == 0 else "C" if len(point) == 6 else "L"
            pairs = zip(point[::2], point[1::2])
            coords = [number(n) for x, y in pairs for n in self.warp(x, y)]
            commands.append(op + " ".join(coords))
        return "".join(commands)

    def circle(self, x, y, r, color):
        self.svg.add(f'<circle cx="{number(x)}" cy="{number(y)}" r="{number(r)}" fill="{color}"/>')

    def fill(self, color, *points):
        self.svg.add(f'<path d="{self.path(points)}Z" fill="{color}"/>')

    def stroke(self, color, weight, *points):
        self.svg.add(
            f'<path d="{self.path(points)}" fill="none" stroke="{color}" stroke-width="{number(weight)}" stroke-linecap="round" stroke-linejoin="round"/>'
        )

    def glow(self, x, y, radius, color):
        # A transformed circle keeps its gradient in renderers that drop
        # object-bounding-box gradients on very thin ellipses.
        name = "warm" if color[0] == 255 else "cool"
        grad = f"url(#{name})"
        self.circle(x, y, radius, grad)
        self.svg.add(f'<g transform="translate({x} {y}) scale({radius})">')
        for angle, length, width in [
            (0, 1, 0.025),
            (90, 1, 0.025),
            (45, 0.54, 0.022),
            (-45, 0.54, 0.022),
        ]:
            fill = grad if abs(angle) == 45 else f"url(#{name}Ray)"
            self.svg.add(
                f'<circle r="1" fill="{fill}" transform="rotate({angle}) scale({length} {width})"/>'
            )
        self.svg.add("</g>")


def drawing(canvas, warp=lambda x, y: (x, y)):
    if isinstance(canvas, SVG):
        return SvgPen(canvas, warp)
    return RasterPen(canvas, warp)


def kana(image, char, x, y, size, color=BRONZE):
    def warp(u, v):
        return x + size * u / 100, y + size * v / 100

    d = drawing(image, warp)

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
    a = drawing(img, lambda x, y: (338 + x, 213 + y * 0.979))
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
    b = drawing(img, lambda x, y: (337 + x, 495 + y))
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

    def shape(d, inset, color):
        d.circle(512, 505, 369 - inset, color)
        t = inset
        d.fill(
            color,
            (293 + t, 689),
            (295 + t, 803, 265 + 1.5 * t, 878 - t, 202 + 2.35 * t, 935 - 1.47 * t),
            (302 + 0.68 * t, 925 - 0.85 * t, 387, 869 - 1.69 * t, 451, 783 - 2.25 * t),
        )

    if isinstance(img, SVG):
        d = drawing(img)
        shape(d, 0, "url(#rim)")
        shape(d, 12, INK)
        shape(d, 23, PAPER)
    else:

        def mask(inset):
            out = Image.new("L", img.size)
            shape(drawing(out), inset, 255)
            return out

        gold = Image.new("RGB", (1, img.width))
        for y in range(img.width):
            t = y / img.width
            gold.putpixel((0, y), (255, int(237 - 53 * t), int(177 - 87 * t)))
        img.paste(gold.resize(img.size), mask=mask(0))
        img.paste(INK, (0, 0, img.width, img.width), mask(12))
        img.paste(PAPER, (0, 0, img.width, img.width), mask(23))
    lettering(img)


def stars(img):
    """Pinpricks in the gas and a few warm, four-point stars in the dark sky."""
    rng = random.Random(SEED)
    d = drawing(img)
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
    def light_map(x, y, radius, color):
        scale = img.width / 1024
        x, y = round(x * scale), round(y * scale)
        extent = math.ceil(radius * scale)
        pos = (np.arange(-extent, extent + 1, dtype=np.float32)) / (radius * scale)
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
        box = (x - extent, y - extent, x + extent + 1, y + extent + 1)
        img.paste(ImageChops.add(img.crop(box), Image.fromarray(light)), box)

    def flare(x, y, radius, color):
        if isinstance(img, SVG):
            d.glow(x, y, radius, color)
        else:
            light_map(x, y, radius, color)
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


def cloud_shapes(svg, sky):
    """Fit overlapping pools of light to the seeded gas, from broad haze to fine knots."""
    field = sky.resize((1024, 1024), Image.Resampling.LANCZOS)
    # Share a small set of radial gradients throughout the drawing.
    palette = field.quantize(128, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
    # Median cut undersamples the rare near-white patches in the two knots.
    rgb_values = palette.getpalette()[: 128 * 3]
    for luma in range(168, 256, 8):
        rgb_values.extend((luma, min(255, luma + 15), 255))
    palette.putpalette(rgb_values)
    colors = [tuple(rgb_values[i : i + 3]) for i in range(0, len(rgb_values), 3)]
    stops = [(0, 0.82), (0.24, 0.69), (0.5, 0.35), (0.75, 0.07), (1, 0)]
    for i, rgb in enumerate(colors):
        svg.gradient(f"g{i}", "#%02x%02x%02x" % rgb, stops)
    rng = random.Random(SEED)
    base = "#02091e"
    current = Image.new("RGB", field.size, base)
    svg.add(f'<rect width="1024" height="1024" fill="{base}"/>')
    for radius, threshold in [(160, 2), (85, 2), (44, 3), (22, 4), (12, 7), (7, 11), (4, 16), (2, 27)]:
        # At each scale model only the light the larger clouds missed.
        n = min(1024, round(3200 / radius))
        target = field.resize((n, n), Image.Resampling.BICUBIC).resize(
            field.size, Image.Resampling.BICUBIC
        )
        # Compensate for the partial opacity at the center of the gradient.
        richer = Image.blend(current, target, 1.18)
        ids = richer.quantize(palette=palette, dither=Image.Dither.NONE)
        axis = np.arange(-radius, radius + 1) / (radius + 0.5)
        alpha = np.interp(np.hypot(axis, axis[:, None]), *zip(*stops))
        mask = Image.fromarray(np.rint(255 * alpha).astype("uint8"))
        step = max(1, round(radius * 0.62))
        # Skip regions hidden by the balloon or far from the diagonal band.
        points = [
            (min(1023, x + rng.randrange(step)), min(1023, y + rng.randrange(step)))
            for x in range(0, 1024, step)
            for y in range(0, 1024, step)
            if 420 - step < x + y < 1630 and (x - 512) ** 2 + (y - 505) ** 2 > (343 - radius) ** 2
        ]
        rng.shuffle(points)
        for x, y in points:
            r, g, b = current.getpixel((x, y))
            u, v, w = target.getpixel((x, y))
            if max(abs(r - u), abs(g - v), abs(b - w)) < threshold:
                continue
            i = ids.getpixel((x, y))
            current.paste(colors[i], (x - radius, y - radius, x + radius + 1, y + radius + 1), mask)
            svg.add(f'<circle cx="{x + 0.5}" cy="{y + 0.5}" r="{radius + 0.5}" fill="url(#g{i})"/>')


def export_vectors(out, sky):
    """Use the same geometries as the app, inset the mark under round launcher masks."""
    out.mkdir(parents=True, exist_ok=True)
    mark = SVG()
    mark.defs.append(
        '<linearGradient id="rim" gradientUnits="userSpaceOnUse" x1="0" x2="0" y1="0" y2="1024">'
        '<stop offset="0" stop-color="#ffedb1"/><stop offset="1" stop-color="#ffb85a"/>'
        "</linearGradient>"
    )
    balloon(mark)
    mark.save(out / "Seiun-Mark.svg")

    icon = SVG()
    cloud_shapes(icon, sky)
    stops = [(0, 1), (0.06, 0.96), (0.12, 0.54), (0.2, 0.26), (0.3, 0.13), (0.6, 0.022), (1, 0)]
    icon.gradient("warm", "#ffbd57", stops)
    icon.gradient("cool", "#d3ebff", stops)
    rays = [(0, 1), (0.25, 0.92), (0.5, 0.48), (0.8, 0.085), (1, 0)]
    icon.gradient("warmRay", "#ffdb90", rays)
    icon.gradient("coolRay", "#f1faff", rays)
    stars(icon)
    icon.defs.extend(mark.defs)
    # Keep a separate group so the type and balloon can be edited together.
    for name, transform in [
        ("Seiun.svg", ""),
        # The farthest tip is 524.4 units from center. In a 72dp Android
        # viewport, 0.89 keeps it just inside the 33dp safe radius.
        ("Seiun-Android.svg", ' transform="translate(512 512) scale(.89) translate(-512 -512)"'),
        ("Seiun-Round.svg", ' transform="translate(512 512) scale(.95) translate(-512 -512)"'),
    ]:
        icon.save(out / name, [f'<g id="mark"{transform}>', *mark.content, "</g>"])


def render_svg(path):
    """Rasterize the actual vector master at 3x before making the platform PNGs."""
    import skia

    dom = skia.SVGDOM.MakeFromStream(skia.MemoryStream(path.read_bytes()))
    if dom is None:
        raise ValueError(f"Invalid icon SVG: {path}")
    surface = skia.Surface(SIZE, SIZE)
    canvas = surface.getCanvas()
    canvas.clear(skia.ColorTRANSPARENT)
    canvas.scale(SIZE / 1024, SIZE / 1024)
    dom.render(canvas)
    pixels = surface.makeImageSnapshot().toarray(
        colorType=skia.ColorType.kRGBA_8888_ColorType,
        alphaType=skia.AlphaType.kUnpremul_AlphaType,
    )
    if pixels[:, :, 3].min() != 255:
        raise ValueError(f"App icon must be opaque: {path}")
    return Image.fromarray(pixels).convert("RGB")


def save_square(img, path, size):
    path.parent.mkdir(parents=True, exist_ok=True)
    if img.size != (size, size):
        img = img.resize((size, size), Image.Resampling.LANCZOS)
    img.save(path, format="PNG")


def export(out, *, svg_only=False, size=None):
    if size is not None and size <= 0:
        raise ValueError("Size must be positive")
    if size is not None:
        master = nebula(max(SIZE, size))
        stars(master)
        balloon(master)
        save_square(master, out / f"Seiun-{size}.png", size)
        return

    export_vectors(out, nebula())
    if svg_only:
        return
    master = render_svg(out / "Seiun.svg")
    save_square(master, out / "Seiun.png", SIZE)
    catalog = out / "ios/Assets.xcassets"
    save_square(master, catalog / "AppIcon.appiconset/Seiun1024.png", 1024)
    save_square(master, catalog / "SeiunMark.imageset/SeiunMark.png", 640)

    # The existing Android adaptive launcher shows the central 72dp of 108dp.
    # Continue the sky into the outer area so shifting the icon reveals no seam.
    android = out / "android"
    save_square(master, android / "docs/icon-source/seiun.png", 1254)
    adaptive = render_svg(out / "Seiun-Android.svg")
    pad = SIZE // 4
    full = Image.new("RGB", (SIZE + 2 * pad, SIZE + 2 * pad))
    full.paste(adaptive, (pad, pad))
    for x, u in [(0, 0), (pad + SIZE, SIZE - 1)]:
        side = adaptive.crop((u, 0, u + 1, SIZE)).resize((pad, SIZE))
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
        help="Output folder (default: Seiun-Icon)",
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--svg",
        action="store_true",
        help="Export the scalable icons and transparent mark only",
    )
    mode.add_argument(
        "--size", type=int, metavar="PIXELS", help="Render the original procedural PNG at a custom size"
    )
    args = parser.parse_args()
    if args.size is not None and args.size <= 0:
        parser.error("Size must be positive")
    export(args.out, svg_only=args.svg, size=args.size)
    print(f"Saved artwork in {args.out}")
