#!/usr/bin/env python3
"""Build the data for one jukebox volume.

usage: convert.py VOLUME.json BUILD_DIR [ROM_MB]

Playback model (see src/main.asm):
  * Channel 3 outputs a constant level forever.
  * A timer interrupt writes the master volume register NR50 once per
    sample, so the master volume *is* the waveform. Left and right
    (1..8 each) are set separately; their sum gives 15 levels (codes 0..14).
  * Two 4-bit codes per byte (high nibble first), 16 bytes (32 samples)
    per "block".
  * The sample rate is 262144 / N Hz (timer clock / TMA divider). The
    highest rate whose data fits in the ROM size is picked automatically.

Also generated: a 14-band spectrum per visualizer frame (8 bytes, one
frame every VIZ_K blocks), 56x56 cover art, header tiles and text.
"""
import json
import os
import subprocess
import sys

import numpy as np

import cover
import font

LEVELS = 15
BANK_SIZE = 0x4000
TIMER_CLOCK = 262144
VIZ_BANDS = 14
VIZ_FPS = 30
PANEL_COLS = 12
PANEL_ROWS = 4
COVER_BASE = 96           # first tile of the cover art
HEADER_BASE = 78          # first tile of the inverted header text
COLOR_COVER_SIZE = 896    # GBC cover: 784 tile bytes, 49 attributes, 48 palette bytes, padding


def duration(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                          "-of", "csv=p=0", path], check=True, capture_output=True, text=True)
    return float(out.stdout)


def decode(path, rate, lowpass):
    af = "highpass=f=50" + (f",lowpass=f={lowpass}" if lowpass else "")
    cmd = ["ffmpeg", "-v", "error", "-i", path, "-ac", "1", "-af", af,
           "-ar", str(rate), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, check=True, stdout=subprocess.PIPE).stdout
    return np.frombuffer(raw, dtype=np.float32).astype(np.float64)


def trim(x, rate):
    """Index range without leading/trailing silence."""
    nz = np.nonzero(np.abs(x) > 0.01)[0]
    return (nz[0], nz[-1] + 1) if len(nz) else (0, len(x))


def compress(x, rate, thr_db=-20, ratio=3.0):
    """Dynamic range compression: quiet parts are turned up so the song is
    louder on average (the hardware's maximum level can't go higher)."""
    blk = max(1, int(rate * 0.01))                        # 10 ms blocks
    n = len(x) // blk
    rms = np.sqrt((x[:n * blk].reshape(n, blk) ** 2).mean(1) + 1e-12)
    env = np.empty(n)
    e = rms[0]
    for i, r in enumerate(rms):                           # fast attack, ~330 ms release
        e = r if r > e else e * 0.97 + r * 0.03
        env[i] = e
    lvl = 20 * np.log10(env / np.percentile(env, 95) + 1e-9)
    gain_db = (np.where(lvl > thr_db, (thr_db - lvl) * (1 - 1 / ratio), 0)
               - thr_db * (1 - 1 / ratio))
    gain = np.interp(np.arange(len(x)), np.arange(n) * blk + blk / 2, 10 ** (gain_db / 20))
    return x * gain


def to_4bit(x, rate, loudness=1):
    x = x - np.mean(x)
    if loudness:
        x = compress(x, rate)
        peak, drive = np.percentile(np.abs(x), 99.0) or 1.0, 2.2
    else:                                                 # the original, gentler mastering
        peak, drive = np.percentile(np.abs(x), 99.7) or 1.0, 1.15
    x = np.tanh(drive * x / peak) / np.tanh(drive)        # loud, soft-clipped
    x = (x + 1.0) * (LEVELS - 1) / 2                      # 0 .. 14
    out = np.empty(len(x), dtype=np.uint8)
    err = 0.0
    for i, v in enumerate(x):                             # noise-shaped rounding
        w = v - err * 0.9
        q = min(LEVELS - 1, max(0, int(round(w))))
        err = q - w
        out[i] = q
    return out


def pack(samples):
    n = (len(samples) + 31) // 32
    pad = np.full(n * 32, LEVELS // 2, dtype=np.uint8)
    pad[:len(samples)] = samples
    return (pad[0::2] << 4 | pad[1::2]).astype(np.uint8).tobytes(), n


def spectrum_frames(path, t0, nframes, frame_secs):
    """Per frame: 14 levels 0..15 (log-spaced bands, 50 Hz - 9 kHz)."""
    sr = 22050
    x = decode(path, sr, None)
    n = 1024
    win = np.hanning(n)
    edges = np.logspace(np.log10(50), np.log10(9000), VIZ_BANDS + 1)
    freqs = np.fft.rfftfreq(n, 1 / sr)
    band = [(freqs >= edges[b]) & (freqs < edges[b + 1]) for b in range(VIZ_BANDS)]
    centres = ((t0 + (np.arange(nframes) + 0.5) * frame_secs) * sr).astype(int)
    xp = np.concatenate([np.zeros(n), x, np.zeros(n)])
    db = np.empty((nframes, VIZ_BANDS))
    for s in range(0, nframes, 2000):
        idx = centres[s:s + 2000, None] + np.arange(n)[None, :] + n // 2
        spec = np.abs(np.fft.rfft(xp[np.clip(idx, 0, len(xp) - 1)] * win, axis=1)) ** 2
        for b in range(VIZ_BANDS):
            db[s:s + 2000, b] = 10 * np.log10(spec[:, band[b]].mean(axis=1) + 1e-12)
    # Per band: quiet moments near the bottom, the loudest 1% at the top,
    # curved so bars spend most of their time in the middle and bounce.
    lo, hi = np.percentile(db, 8, axis=0), np.percentile(db, 99, axis=0)
    lev = np.clip((db - lo) / np.maximum(hi - lo, 1e-3), 0, 1) ** 1.6 * 15
    fall = 15 / (0.6 / frame_secs)                        # full drop in 0.6 s
    for f in range(1, nframes):
        lev[f] = np.maximum(lev[f], lev[f - 1] - fall)
    return np.round(lev).astype(np.uint8)


def wrap(text, width):
    lines, cur = [], ""
    for word in text.split():
        while len(word) > width:
            if cur:
                lines.append(cur); cur = ""
            lines.append(word[:width]); word = word[width:]
        if not cur:
            cur = word
        elif len(cur) + 1 + len(word) <= width:
            cur += " " + word
        else:
            lines.append(cur); cur = word
    if cur:
        lines.append(cur)
    return lines


def check_text(s):
    ok = set(chr(c) for c in range(32, 96))
    bad = [c for c in s if c not in ok]
    assert not bad, f"unsupported characters {bad} in {s!r} (use capitals)"
    return s


def asm_str(s):
    return 'db "' + check_text(s).replace("\\", "\\\\").replace('"', '\\"') + '"'


def nr50(code):
    s = code + 2
    left, right = (s + 1) // 2, s // 2
    return (left - 1) << 4 | (right - 1)


# Fixed layout of the per-volume data in bank 0 (src/main.asm and the web
# converter in web/index.html use the same addresses).
VOL_ADDR = 0x2400
OFF_TABLE, OFF_SHORT, OFF_PANEL, OFF_HMAP, OFF_HTILES, OFF_COVERS = 0x10, 0xF0, 0x184, 0x334, 0x348, 0x468
VOL_SIZE = 0x4000 - VOL_ADDR


def volume_block(header_text, songs, entries, viz_off, color_off, covers, n, bps, viz_k):
    """Bytes for $2400-$3FFF: settings, song table, text, covers, header tiles."""
    blk = bytearray(VOL_SIZE)
    blk[0:5] = bytes([len(songs), 256 - n, bps & 255, bps >> 8, viz_k])
    bcd = lambda v: (v // 10) << 4 | v % 10
    for i, (e, song) in enumerate(zip(entries, songs)):
        bank, addr = 1 + e["off"] // BANK_SIZE, 0x4000 + e["off"] % BANK_SIZE
        rem = e["nblocks"] - 1
        pix = -(-e["nblocks"] // 96)
        voff, start, coff = viz_off[i] + BANK_SIZE, e["off"] + BANK_SIZE, color_off[i]
        short = VOL_ADDR + OFF_SHORT + i * 20
        panel = VOL_ADDR + OFF_PANEL + i * 48
        cov = VOL_ADDR + OFF_COVERS + i * 784
        ent = bytes([bank & 255, bank >> 8, addr & 255, addr >> 8, rem & 255, rem >> 8 & 255, rem >> 16,
                     pix & 255, pix >> 8, bcd(e["secs"] // 60), bcd(e["secs"] % 60),
                     short & 255, short >> 8, panel & 255, panel >> 8, cov & 255, cov >> 8,
                     voff & 255, voff >> 8 & 255, voff >> 16, start & 255, start >> 8 & 255, start >> 16,
                     e["secs"] & 255, e["secs"] >> 8, coff & 255, coff >> 8 & 255, coff >> 16, 0, 0, 0, 0])
        blk[OFF_TABLE + i * 32:OFF_TABLE + i * 32 + 32] = ent
        blk[OFF_SHORT + i * 20:OFF_SHORT + i * 20 + 19] = check_text(song["short"]).encode().ljust(19, b"\0")
        lines = wrap(song["title"], PANEL_COLS) + wrap(song["artist"], PANEL_COLS)
        lines += [""] * (PANEL_ROWS - len(lines))
        blk[OFF_PANEL + i * 48:OFF_PANEL + i * 48 + 48] = check_text("".join(l.ljust(PANEL_COLS) for l in lines)).encode()
        blk[OFF_COVERS + i * 784:OFF_COVERS + (i + 1) * 784] = bytes(covers[i])
    header = check_text(header_text.center(20))
    assert len(header) == 20
    uniq = sorted(set(header))
    assert len(uniq) <= COVER_BASE - HEADER_BASE, "header uses too many different letters"
    blk[OFF_HMAP:OFF_HMAP + 20] = bytes(HEADER_BASE + uniq.index(c) for c in header)
    tiles = []
    for ch in uniq:
        tiles += font.tile_bytes(font.glyph_rows(ch, invert=True))
    blk[OFF_HTILES:OFF_HTILES + len(tiles)] = bytes(tiles)
    return bytes(blk)


def cover_index(song, base):
    """4-shade cover for the original Game Boy (a text card when there's no art)."""
    if song.get("cover"):
        return cover.quantize(cover.load_gray(os.path.join(base, song["cover"])))
    return cover.placeholder(wrap(song["artist"], 9)[:4], font.G)


def choose_rate(durations, rom_bytes):
    avail = rom_bytes - BANK_SIZE - COLOR_COVER_SIZE * (len(durations) + 1)  # bank 0 = code
    for n in range(32, 257):
        rate = TIMER_CLOCK / n
        bps = rate / 32
        k = max(1, round(bps / VIZ_FPS))
        need = sum(np.ceil(d * bps) * 16 + np.ceil(d * bps / k + 1) * 8 for d in durations)
        if need * 1.01 < avail:
            return n
    sys.exit("songs too long for this ROM size")


def main():
    vol_path, build = sys.argv[1], sys.argv[2]
    vol = json.load(open(vol_path))
    rom_mb = int(sys.argv[3]) if len(sys.argv) > 3 else vol.get("rom_mb", 8)
    rom_bytes = rom_mb << 20
    base = os.path.dirname(os.path.abspath(vol_path))
    songs = vol["songs"]
    assert 1 <= len(songs) <= 7, "the menu has room for 7 songs"
    files = [os.path.join(base, s["file"]) for s in songs]
    for song in songs:                                # check text before the slow part
        assert len(check_text(song["short"])) <= 18, f"list name over 18 characters: {song['short']}"
        lines = wrap(check_text(song["title"]), PANEL_COLS) + wrap(check_text(song["artist"]), PANEL_COLS)
        assert len(lines) <= PANEL_ROWS, f"title + artist need more than 4 lines: {lines}"

    n = choose_rate([duration(f) for f in files], rom_bytes)
    rate = TIMER_CLOCK / n
    bps = rate / 32                                   # blocks per second
    viz_k = max(1, round(bps / VIZ_FPS))
    frame_secs = viz_k * 32 / rate
    print(f"{vol['header']}: {rom_mb} MB ROM -> {rate:.0f} Hz, visualizer {bps / viz_k:.1f} fps")

    os.makedirs(build, exist_ok=True)
    audio, viz, entries = bytearray(), [], []
    for i, (song, path) in enumerate(zip(songs, files)):
        x = decode(path, round(rate), int(rate * 0.45))
        a, b = trim(x, rate)
        data, nblocks = pack(to_4bit(x[a:b], rate, vol.get("loudness", 1)))
        nframes = nblocks // viz_k + 2
        lev = spectrum_frames(path, a / round(rate), nframes, frame_secs)
        frames = np.zeros((nframes, 16), dtype=np.uint8)
        frames[:, :VIZ_BANDS] = lev
        viz.append((frames[:, 0::2] << 4 | frames[:, 1::2]).astype(np.uint8).tobytes())
        entries.append(dict(off=len(audio), nblocks=nblocks))
        audio += data
        secs = int(nblocks / bps)
        entries[-1]["secs"] = secs
        print(f"  {i + 1}. {song['title']}: {secs // 60}:{secs % 60:02d}")

    # Visualizer data follows the audio (8-byte aligned, never crosses a bank).
    viz_off = []
    for v in viz:
        viz_off.append(len(audio))
        audio += v
    # Game Boy Color covers follow (16-byte aligned, so a 16-byte copy never crosses a bank).
    while len(audio) % 16:
        audio.append(0)
    color_off = []
    for i, song in enumerate(songs):
        idx = cover_index(song, base)
        if song.get("cover"):
            cidx, assign, pals = cover.quantize_color(cover.load_rgb(os.path.join(base, song["cover"])))
        else:
            cidx, assign, pals = cover.placeholder_color(idx)
        cover.preview_color(cidx, assign, pals).save(os.path.join(build, f"cover{i}_color.png"))
        blob = cover.to_tiles(cidx) + [2 + int(p) for p in assign] + cover.cgb_palette_bytes(pals)
        blob += [0] * (COLOR_COVER_SIZE - len(blob))
        color_off.append(len(audio) + BANK_SIZE)
        audio += bytes(blob)
    if len(audio) + BANK_SIZE > rom_bytes:
        sys.exit(f"data too large: {len(audio)} bytes")
    open(os.path.join(build, "audio.bin"), "wb").write(audio)
    nbanks = -(-len(audio) // BANK_SIZE)
    with open(os.path.join(build, "banks.asm"), "w") as f:
        for b in range(nbanks):
            size = min(BANK_SIZE, len(audio) - b * BANK_SIZE)
            f.write(f'SECTION "Audio{b}", ROMX[$4000], BANK[{1 + b}]\n'
                    f'    INCBIN "{os.path.join(build, "audio.bin")}", {b * BANK_SIZE}, {size}\n')

    covers = []
    for i, song in enumerate(songs):
        idx = cover_index(song, base)
        cover.preview(idx).save(os.path.join(build, f"cover{i}.png"))
        covers.append(cover.to_tiles(idx))
    block = volume_block(vol["header"], songs, entries, viz_off, color_off, covers, n, round(bps), viz_k)
    open(os.path.join(build, "voldata.bin"), "wb").write(block)
    out = [f'SECTION "VolumeData", ROM0[${VOL_ADDR:04X}]\n    INCBIN "{os.path.join(build, "voldata.bin")}"\n']
    # NR50 lookup: page for the high nibble of a byte, then for the low nibble
    out.append('SECTION "NR50 LUT", ROM0, ALIGN[8]\nNr50Lut:\n')
    for shift in (4, 0):
        out.append(font.db_lines([nr50(min(b >> shift & 15, LEVELS - 1)) for b in range(256)]))
    open(os.path.join(build, "songs.inc"), "w").write("".join(out))
    print(f"  {len(audio)} bytes of data in {nbanks} banks (+ bank 0)")


if __name__ == "__main__":
    main()
