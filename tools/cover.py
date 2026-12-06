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


# ---- Game Boy Color: 6 palettes of 4 colours, one palette per 8x8 tile ----
CGB_PALETTES = 6


def load_rgb(path):
    """56x56 RGB floats 0..1, with a little extra saturation and brightness:
    the Game Boy Color screen is darker and duller than a monitor."""
    im = Image.open(path).convert("RGB")
    w, h = im.size
    side = min(w, h)
    im = im.crop(((w - side) // 2, (h - side) // 2, (w + side) // 2, (h + side) // 2))
    im = im.resize((SIZE * 4, SIZE * 4), Image.LANCZOS).resize((SIZE, SIZE), Image.LANCZOS)
    im = ImageOps.autocontrast(im, cutoff=0.5)
    im = ImageEnhance.Color(im).enhance(1.3).filter(ImageFilter.UnsharpMask(1, 50, 2))
    a = np.asarray(im, dtype=float) / 255
    return a ** 0.85


def _kmeans(px, k, iters=12, seed=0):
    px = px.reshape(-1, px.shape[-1])
    uniq = np.unique(px, axis=0)
    if len(uniq) <= k:
        return np.vstack([uniq, np.repeat(uniq[-1:], k - len(uniq), axis=0)])
    # deterministic init: spread along luminance
    order = np.argsort(px.sum(1))
    c = px[order[np.linspace(0, len(px) - 1, k).astype(int)]].copy()
    for _ in range(iters):
        d = ((px[:, None, :] - c[None]) ** 2).sum(-1)
        lab = d.argmin(1)
        for j in range(k):
            m = lab == j
            if m.any():
                c[j] = px[m].mean(0)
    return c


def _tile_err(tile, pal):
    return ((tile.reshape(-1, 1, 3) - pal[None]) ** 2).sum(-1).min(1).sum()


def snap(c):
    return np.round(np.clip(c, 0, 1) * 31) / 31


def quantize_color(rgb, npal=CGB_PALETTES):
    """Return (index image 0..3, per-tile palette number 0..npal-1, palettes npal x 4 x 3)."""
    tiles = [rgb[ty * 8:ty * 8 + 8, tx * 8:tx * 8 + 8] for ty in range(7) for tx in range(7)]
    # start: group tiles by their own 4-colour palettes
    own = np.array([np.sort(_kmeans(t, 4), axis=0).ravel() for t in tiles])
    groups = _kmeans(own.reshape(-1, 1, 12), npal).reshape(npal, 12) if len(own) > npal else own
    assign = ((own[:, None] - groups[None]) ** 2).sum(-1).argmin(1)
    pals = np.zeros((npal, 4, 3))
    for _ in range(8):
        for p in range(npal):
            members = [tiles[i] for i in range(49) if assign[i] == p]
            if not members:                       # reseed an empty palette with the worst tile
                worst = max(range(49), key=lambda i: _tile_err(tiles[i], pals[assign[i]]))
                members = [tiles[worst]]
                assign[worst] = p
            pals[p] = snap(_kmeans(np.concatenate([m.reshape(-1, 3) for m in members]), 4))
        assign = np.array([min(range(npal), key=lambda p: _tile_err(t, pals[p])) for t in tiles])
    # brightest colour first, so index 0 is the lightest (also nicer if shown in grey)
    for p in range(npal):
        pals[p] = pals[p][np.argsort(-(pals[p] @ [0.3, 0.59, 0.11]))]
    # damped error diffusion, each pixel limited to its tile's palette
    img = rgb.copy()
    idx = np.zeros((SIZE, SIZE), dtype=np.uint8)
    for y in range(SIZE):
        for x in range(SIZE):
            pal = pals[assign[(y // 8) * 7 + x // 8]]
            v = img[y, x]
            i = int(((pal - v) ** 2).sum(1).argmin())
            idx[y, x] = i
            e = (v - pal[i]) * 0.6
            if x + 1 < SIZE: img[y, x + 1] += e * 7 / 16
            if y + 1 < SIZE:
                if x > 0: img[y + 1, x - 1] += e * 3 / 16
                img[y + 1, x] += e * 5 / 16
                if x + 1 < SIZE: img[y + 1, x + 1] += e / 16
    return idx, assign.astype(np.uint8), pals


def placeholder_color(idx):
    """Colour version of placeholder(): one palette, cream text on deep red."""
    pals = np.zeros((CGB_PALETTES, 4, 3))
    pals[:] = np.array([[1, 0.96, 0.82], [0.8, 0.6, 0.5], [0.55, 0.1, 0.12], [0.18, 0.04, 0.06]])
    return idx, np.zeros(49, dtype=np.uint8), snap(pals)


def cgb_palette_bytes(pals):
    out = []
    for pal in pals:
        for r, g, b in np.round(pal * 31).astype(int):
            v = r | g << 5 | b << 10
            out += [v & 255, v >> 8]
    return out


def preview_color(idx, assign, pals, scale=4):
    rgb = np.zeros((SIZE, SIZE, 3))
    for y in range(SIZE):
        for x in range(SIZE):
            rgb[y, x] = pals[assign[(y // 8) * 7 + x // 8]][idx[y, x]]
    return Image.fromarray((rgb * 255).astype(np.uint8)).resize((SIZE * scale, SIZE * scale), Image.NEAREST)
