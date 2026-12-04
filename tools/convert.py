#!/usr/bin/env python3
"""Convert MP3s into Game Boy 4-bit PCM data for the jukebox ROM.

Playback model (see src/main.asm):
  * Channel 3 outputs a constant level (wave RAM all $F) forever.
  * A timer interrupt at 8192 Hz writes the master volume register NR50,
    so the master volume *is* the waveform. Left and right volume (1..8
    each) are set separately; their sum gives 15 levels (codes 0..14).
  * Two 4-bit codes per byte (high nibble first), 16 bytes per "block",
    256 blocks per second.

Output (into build/):
  audio.bin   - all songs back-to-back, 16 bytes per block
  banks.asm   - ROMX sections that INCBIN audio.bin, one per 16 KiB bank
  songs.inc   - song table + strings
"""
import json
import os
import subprocess
import sys

import numpy as np

RATE = 8192
LEVELS = 15              # codes 0..14
BANK_SIZE = 0x4000
MAX_BANKS = 512          # MBC5, 8 MiB
FIRST_BANK = 1

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BUILD = os.path.join(ROOT, "build")


def decode(path):
    cmd = ["ffmpeg", "-v", "error", "-i", path, "-ac", "1",
           "-af", "highpass=f=50,lowpass=f=3700",
           "-ar", str(RATE), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, check=True, stdout=subprocess.PIPE).stdout
    return np.frombuffer(raw, dtype=np.float32).astype(np.float64)


def to_4bit(x):
    # Trim leading/trailing silence.
    nz = np.nonzero(np.abs(x) > 0.01)[0]
    if len(nz):
        x = x[nz[0]:nz[-1] + 1]
    x = x - np.mean(x)
    # Normalise loudly (4 bits needs every bit) with a soft clipper.
    ref = np.percentile(np.abs(x), 99.7) or 1.0
    x = np.tanh(1.15 * x / ref) / np.tanh(1.15)
    x = (x + 1.0) * (LEVELS - 1) / 2  # 0 .. 14
    # First-order noise-shaped quantisation.
    out = np.empty(len(x), dtype=np.uint8)
    err = 0.0
    for i, v in enumerate(x):
        w = v - err * 0.9
        q = min(LEVELS - 1, max(0, int(round(w))))
        err = q - w
        out[i] = q
    return out


def pack(samples):
    """32 samples (16 bytes) per block, high nibble first."""
    n = (len(samples) + 31) // 32
    pad = np.full(n * 32, LEVELS // 2, dtype=np.uint8)
    pad[:len(samples)] = samples
    return (pad[0::2] << 4 | pad[1::2]).astype(np.uint8).tobytes(), n


VOLUMES = [1.0, 0.7, 0.45, 0.25]


def nr50(code):
    s = code + 2                     # 2..16 = left + right
    left, right = (s + 1) // 2, s // 2
    return (left - 1) << 4 | (right - 1)


def write_lut(path):
    """For each volume: a page mapping a data byte to the NR50 value of its
    high nibble, then a page for its low nibble."""
    with open(path, "w") as f:
        f.write('SECTION "NR50 LUT", ROM0, ALIGN[8]\nNr50Lut:\n')
        for vol in VOLUMES:
            def code(c):
                c = min(c, LEVELS - 1)
                mid = (LEVELS - 1) / 2
                return int(round(mid + (c - mid) * vol))
            for shift in (4, 0):
                vals = [nr50(code(b >> shift & 15)) for b in range(256)]
                for i in range(0, 256, 16):
                    f.write("    db " + ",".join(f"${v:02X}" for v in vals[i:i + 16]) + "\n")
        f.write(f"DEF NUM_VOLUMES EQU {len(VOLUMES)}\n"
                f"DEF NR50_CENTER EQU ${nr50((LEVELS - 1) // 2):02X}\n")


def asm_str(s):
    s = s.upper()
    ok = set(" !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_")
    assert all(c in ok for c in s), s
    return 'db "' + s.replace("\\", "\\\\").replace('"', '\\"') + '", 0'


def main():
    songs = json.load(open(sys.argv[1]))
    os.makedirs(BUILD, exist_ok=True)
    audio = bytearray()
    table, strings = [], []
    for i, song in enumerate(songs):
        print(f"converting {song['title']} ...", flush=True)
        assert len(song["short"]) <= 18 and len(song["title"]) <= 20 and len(song["artist"]) <= 20, song
        data, nblocks = pack(to_4bit(decode(song["file"])))
        off = len(audio)
        audio += data
        bank = FIRST_BANK + off // BANK_SIZE
        addr = 0x4000 + off % BANK_SIZE
        secs = nblocks // 256
        pix = -(-nblocks // 144)
        bcd = lambda v: (v // 10) << 4 | v % 10
        table.append(
            f"    dw {bank}, ${addr:04X}\n"
            f"    db ${(nblocks - 1) & 255:02X}, ${(nblocks - 1) >> 8 & 255:02X}, ${(nblocks - 1) >> 16:02X}\n"
            f"    dw {pix}\n"
            f"    db ${bcd(secs // 60):02X}, ${bcd(secs % 60):02X}\n"
            f"    dw Str{i}Short, Str{i}Title, Str{i}Artist\n")
        strings.append(f"Str{i}Short: {asm_str(song['short'])}\n"
                       f"Str{i}Title: {asm_str(song['title'])}\n"
                       f"Str{i}Artist: {asm_str(song['artist'])}\n")
        print(f"   {secs // 60}:{secs % 60:02d}, {len(data)} bytes, bank {bank}")

    nbanks = -(-len(audio) // BANK_SIZE)
    if FIRST_BANK + nbanks > MAX_BANKS:
        sys.exit(f"audio too large: needs {nbanks} banks")
    open(os.path.join(BUILD, "audio.bin"), "wb").write(audio)
    write_lut(os.path.join(BUILD, "lut.inc"))
    with open(os.path.join(BUILD, "banks.asm"), "w") as f:
        for b in range(nbanks):
            size = min(BANK_SIZE, len(audio) - b * BANK_SIZE)
            f.write(f'SECTION "Audio{b}", ROMX[$4000], BANK[{FIRST_BANK + b}]\n'
                    f'    INCBIN "build/audio.bin", {b * BANK_SIZE}, {size}\n')
    with open(os.path.join(BUILD, "songs.inc"), "w") as f:
        f.write(f"DEF NUM_SONGS EQU {len(songs)}\n"
                "DEF SONG_ENTRY_SIZE EQU 17\n"
                'SECTION "SongTable", ROM0\nSongTable:\n' + "".join(table) +
                "".join(strings))
    print(f"total {len(audio)} bytes in {nbanks} banks")


if __name__ == "__main__":
    main()
