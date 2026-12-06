#!/usr/bin/env python3
"""Build assets.bin for the Game Boy Advance jukebox (gba/main.c).

usage: gba_convert.py VOLUME.json BUILD_DIR [MAX_MB]

Audio: mono IMA ADPCM, 512-sample blocks (4-byte header + 256 bytes), at
the highest rate up to 32768 Hz whose data fits MAX_MB (default 32).
The ROM is not padded, so smaller volumes make smaller, faster-to-flash files.
Also: 112x112 15-bit covers, a 28-band spectrum every 1024 samples, an
accent color per cover, and the text.
"""
import colorsys
import json
import os
import struct
import subprocess
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageEnhance, ImageOps

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import convert  # noqa: E402  (shared decoding, loudness and text helpers)
import font     # noqa: E402

BLOCK = 512
BLOCK_BYTES = 4 + BLOCK // 2
VIZ_SAMPLES = 1024
BANDS = 28
VIZ_MAX = 100
COVER = 112
CODE_RESERVE = 128 * 1024
HEADER_SIZE = 32
SONG_SIZE = 128
MAX_SONGS = 24             # must match gba/main.c
ADPCM_ENC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "build", "adpcm_enc")


def bytes_needed(durs, rate):
    n = 0
    for d in durs:
        n += -(-int(d * rate) // BLOCK) * BLOCK_BYTES + (int(d * rate) // VIZ_SAMPLES + 2) * BANDS
    return n + len(durs) * COVER * COVER * 2 + CODE_RESERVE + HEADER_SIZE + MAX_SONGS * SONG_SIZE


def choose_rate(durs, max_bytes):
    for reload in range(512, 4096, 8):                 # timer 0 counts the 16.78 MHz clock
        rate = (1 << 24) / reload
        if bytes_needed(durs, rate) * 1.005 < max_bytes:
            return reload, rate
    sys.exit("songs too long for this ROM size")


def master(x, rate):
    """Louder, soft-clipped 16-bit (the GBA output is 8-bit, so a little headroom)."""
    x = x - np.mean(x)
    x = convert.compress(x, rate, thr_db=-20, ratio=2.5)
    peak = np.percentile(np.abs(x), 99.3) or 1.0
    x = np.tanh(1.6 * x / peak) / np.tanh(1.6)
    return np.clip(np.round(x * 32000), -32768, 32767).astype("<i2")


def adpcm(pcm):
    out = subprocess.run([ADPCM_ENC], input=pcm.tobytes(), stdout=subprocess.PIPE, check=True).stdout
    assert len(out) % BLOCK_BYTES == 0
    return out


def spectrum(path, t0, nframes, frame_secs):
    """Per frame: BANDS heights 0..VIZ_MAX (log bands 40 Hz - 12 kHz)."""
    sr = 32000
    x = convert.decode(path, sr, None)
    n = 1024
    win = np.hanning(n)
    edges = np.logspace(np.log10(40), np.log10(12000), BANDS + 1)
    freqs = np.fft.rfftfreq(n, 1 / sr)
    band = [(freqs >= edges[b]) & (freqs < max(edges[b + 1], edges[b] + 2 * sr / n)) for b in range(BANDS)]
    centres = ((t0 + (np.arange(nframes) + 0.5) * frame_secs) * sr).astype(int)
    xp = np.concatenate([np.zeros(n), x, np.zeros(n)])
    db = np.empty((nframes, BANDS))
    for s in range(0, nframes, 2000):
        idx = centres[s:s + 2000, None] + np.arange(n)[None, :] + n // 2
        spec = np.abs(np.fft.rfft(xp[np.clip(idx, 0, len(xp) - 1)] * win, axis=1)) ** 2
        for b in range(BANDS):
            db[s:s + 2000, b] = 10 * np.log10(spec[:, band[b]].mean(axis=1) + 1e-12)
    lo, hi = np.percentile(db, 8, axis=0), np.percentile(db, 99, axis=0)
    lev = np.clip((db - lo) / np.maximum(hi - lo, 1e-3), 0, 1) ** 1.5 * VIZ_MAX
    return np.round(lev).astype(np.uint8)


def rgb555(a):
    a = np.round(np.clip(a, 0, 1) * 31).astype(np.uint16)
    return a[..., 0] | a[..., 1] << 5 | a[..., 2] << 10


def load_cover(path):
    im = Image.open(path).convert("RGB")
    w, h = im.size
    side = min(w, h)
    im = im.crop(((w - side) // 2, (h - side) // 2, (w + side) // 2, (h + side) // 2))
    im = im.resize((COVER, COVER), Image.LANCZOS)
    im = ImageEnhance.Color(ImageOps.autocontrast(im, cutoff=0.3)).enhance(1.15)
    return (np.asarray(im, dtype=float) / 255) ** 0.85       # the GBA screen is darker


def accent_of(rgb):
    """A vivid color from the cover, for the theme."""
    px = rgb.reshape(-1, 3)
    hsv = np.array([colorsys.rgb_to_hsv(*p) for p in px[::7]])
    w = hsv[:, 1] ** 2 * hsv[:, 2]
    if w.sum() < 1.0:                                       # black/white/grey cover
        return (0.35, 0.45, 0.85)
    hist = np.bincount((hsv[:, 0] * 24).astype(int) % 24, weights=w, minlength=24)
    hb = int(np.argmax(hist))
    sel = ((hsv[:, 0] * 24).astype(int) % 24 == hb)
    h = float(np.average(hsv[sel, 0], weights=w[sel]))
    s = min(1.0, max(0.55, float(np.average(hsv[sel, 1], weights=w[sel]))))
    return colorsys.hsv_to_rgb(h, s, 0.9)


def placeholder(artist, accent):
    img = Image.new("RGB", (COVER, COVER), tuple(int(c * 120) for c in accent))
    d = ImageDraw.Draw(img)
    d.rectangle([3, 3, COVER - 4, COVER - 4], outline=tuple(int(c * 255) for c in accent), width=2)
    lines = convert.wrap(artist, 8)[:4]
    y0 = (COVER - len(lines) * 18) // 2
    for n, line in enumerate(lines):
        x0 = (COVER - len(line) * 12) // 2
        for i, ch in enumerate(line):
            for ry, row in enumerate(font.G[ch].split("|")):
                for rx, c in enumerate(row):
                    if c == "#":
                        d.rectangle([x0 + i * 12 + rx * 2, y0 + n * 18 + ry * 2,
                                     x0 + i * 12 + rx * 2 + 1, y0 + n * 18 + ry * 2 + 1], fill=(255, 250, 235))
    return np.asarray(img, dtype=float) / 255


def cstr(s, n):
    b = convert.check_text(s).encode()
    assert len(b) < n, f"text too long: {s}"
    return b.ljust(n, b"\0")


def main():
    vol_path, build = sys.argv[1], sys.argv[2]
    max_mb = int(sys.argv[3]) if len(sys.argv) > 3 else 32
    vol = json.load(open(vol_path))
    base = os.path.dirname(os.path.abspath(vol_path))
    songs = vol["songs"]
    assert 1 <= len(songs) <= MAX_SONGS, f"at most {MAX_SONGS} songs"
    files = [os.path.join(base, s["file"]) for s in songs]
    for s in songs:
        cstr(s["short"], 20); cstr(s["title"], 40); cstr(s["artist"], 40)
    title = vol["header"].replace("JUKEBOX ", "")
    cstr(title, 16)

    reload, rate = choose_rate([convert.duration(f) for f in files], max_mb << 20)
    print(f"{vol['header']} (GBA): up to {max_mb} MB -> {rate:.0f} Hz")
    os.makedirs(build, exist_ok=True)
    data = bytearray(HEADER_SIZE + MAX_SONGS * SONG_SIZE)
    entries = []
    for i, (s, path) in enumerate(zip(songs, files)):
        x = convert.decode(path, round(rate), int(rate * 0.47))
        a, b = convert.trim(x, rate)
        pcm = master(x[a:b], rate)
        audio = adpcm(pcm)
        audio_off = len(data)
        data += audio
        nviz = len(pcm) // VIZ_SAMPLES + 2
        lev = spectrum(path, a / round(rate), nviz, VIZ_SAMPLES / rate)
        while len(data) % 4:
            data.append(0)
        viz_off = len(data)
        data += lev.tobytes()
        while len(data) % 4:
            data.append(0)
        if s.get("cover"):
            rgb = load_cover(os.path.join(base, s["cover"]))
            acc = accent_of(rgb)
        else:
            acc = (0.85, 0.2, 0.22)
            rgb = placeholder(s["artist"], acc)
        Image.fromarray((rgb * 255).astype(np.uint8)).save(os.path.join(build, f"cover{i}.png"))
        cover_off = len(data)
        data += rgb555(rgb).astype("<u2").tobytes()
        accent = int(rgb555(np.array(acc)))
        entries.append(struct.pack("<6IHH20s40s40s", audio_off, len(audio) // BLOCK_BYTES, viz_off, nviz,
                                   cover_off, len(pcm), accent, 0,
                                   cstr(s["short"], 20), cstr(s["title"], 40), cstr(s["artist"], 40)))
        secs = len(pcm) / rate
        print(f"  {i + 1}. {s['title']}: {int(secs) // 60}:{int(secs) % 60:02d}")
    data[:HEADER_SIZE] = struct.pack("<4sIII16s", b"JBX1", len(songs), round(rate), reload, cstr(title, 16))
    for i, e in enumerate(entries):
        data[HEADER_SIZE + i * SONG_SIZE:HEADER_SIZE + (i + 1) * SONG_SIZE] = e
    open(os.path.join(build, "assets.bin"), "wb").write(data)
    with open(os.path.join(build, "assets.s"), "w") as f:
        f.write('    .section .assets, "a"\n    .global assets\n    .balign 4\nassets:\n'
                f'    .incbin "{os.path.abspath(os.path.join(build, "assets.bin"))}"\n')
    with open(os.path.join(build, "..", "gba_font.h"), "w") as f:
        f.write("static const unsigned char font5x7[64][7] = {\n")
        for code in range(32, 96):
            rows = [int(r.replace("#", "1").replace(".", "0"), 2) for r in font.G[chr(code)].split("|")]
            f.write("  {" + ",".join(str(r) for r in rows) + "},\n")
        f.write("};\n")
    print(f"  {len(data)} bytes of data")


if __name__ == "__main__":
    main()
