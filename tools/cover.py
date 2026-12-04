#!/usr/bin/env python3
"""Turn album art into a 56x56, 4-shade Game Boy picture (7x7 tiles)."""
import numpy as np
from PIL import Image, ImageEnhance, ImageFilter, ImageOps

SIZE = 56
SHADES = np.array([255, 170, 85, 0], dtype=float)   # GB colours 0..3


def load_gray(path):
    im = Image.open(path).convert("RGB")
    w, h = im.size
    side = min(w, h)
    im = im.crop(((w - side) // 2, (h - side) // 2, (w + side) // 2, (h + side) // 2))
    im = im.resize((SIZE * 4, SIZE * 4), Image.LANCZOS).resize((SIZE, SIZE), Image.LANCZOS)
    g = ImageOps.autocontrast(im.convert("L"), cutoff=1)
    g = ImageEnhance.Contrast(g).enhance(1.15).filter(ImageFilter.UnsharpMask(1, 60, 2))
    return np.asarray(g, dtype=float)


def quantize(g, dither="fs"):
    """Return array of GB colour indices 0..3 (0 = white)."""
    g = g.copy()
    out = np.zeros(g.shape, dtype=np.uint8)
    if dither == "bayer":
        b = np.array([[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]]) / 16 - 0.47
        t = g + np.tile(b, (SIZE // 4, SIZE // 4)) * 85
        idx = np.clip(np.round((255 - t) / 85), 0, 3)
        return idx.astype(np.uint8)
    for y in range(SIZE):
        for x in range(SIZE):
            v = g[y, x]
            i = int(np.argmin(np.abs(SHADES - v)))
            out[y, x] = i
            e = (v - SHADES[i]) * 0.75          # damped error diffusion = less noise
            if x + 1 < SIZE: g[y, x + 1] += e * 7 / 16
            if y + 1 < SIZE:
                if x > 0: g[y + 1, x - 1] += e * 3 / 16
                g[y + 1, x] += e * 5 / 16
                if x + 1 < SIZE: g[y + 1, x + 1] += e * 1 / 16
    return out


def to_tiles(idx):
    """7x7 tiles, row-major, 16 bytes each (GB 2bpp)."""
    data = []
    for ty in range(7):
        for tx in range(7):
            for y in range(8):
                lo = hi = 0
                for x in range(8):
                    c = idx[ty * 8 + y, tx * 8 + x]
                    if c & 1: lo |= 0x80 >> x
                    if c & 2: hi |= 0x80 >> x
                data += [lo, hi]
    return data


def placeholder(text_lines, glyphs):
    """Dark square with white text, for songs without cover art."""
    idx = np.full((SIZE, SIZE), 3, dtype=np.uint8)
    idx[2:-2, 2:-2] = 2
    total = len(text_lines) * 9
    y0 = (SIZE - total) // 2
    for n, line in enumerate(text_lines):
        x0 = (SIZE - len(line) * 6) // 2
        for i, ch in enumerate(line):
            for ry, row in enumerate(glyphs[ch].split("|")):
                for rx, c in enumerate(row):
                    if c == "#":
                        idx[y0 + n * 9 + ry, x0 + i * 6 + rx] = 0
    return idx


def preview(idx, scale=4):
    return Image.fromarray(SHADES[idx].astype(np.uint8)).resize((SIZE * scale, SIZE * scale), Image.NEAREST)
