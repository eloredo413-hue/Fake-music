#!/bin/sh
# Build the blank player ROMs the web converter fills in (code only, no songs),
# then embed them into web/index.html.
set -e
cd "$(dirname "$0")/.."
T=build/template
mkdir -p $T
python3 tools/font.py build/font.inc
python3 - <<'PY'
import sys; sys.path.insert(0, "tools")
import convert, font
open("build/template/voldata.bin", "wb").write(bytes(convert.VOL_SIZE))
out = [f'SECTION "VolumeData", ROM0[${convert.VOL_ADDR:04X}]\n    INCBIN "build/template/voldata.bin"\n',
       'SECTION "NR50 LUT", ROM0, ALIGN[8]\nNr50Lut:\n']
for shift in (4, 0):
    out.append(font.db_lines([convert.nr50(min(b >> shift & 15, convert.LEVELS - 1)) for b in range(256)]))
open("build/template/songs.inc", "w").write("".join(out))
open("build/template/banks.asm", "w").write("")
PY
rgbasm -I $T/ -I build/ -o $T/main.o src/main.asm
rgblink -o $T/gb.gb $T/main.o
rgbfix -v -c -p 0xFF -m MBC5 -t "JUKEBOX" $T/gb.gb
head -c 16384 $T/gb.gb > $T/gb_template.bin
# GBA: the code with an empty asset block at its end
printf '    .section .assets, "a"\n    .global assets\n    .balign 4\nassets:\n' > $T/assets.s
python3 - <<'PY'
import sys; sys.path.insert(0, "tools"); import font
with open("build/gba_font.h", "w") as f:
    f.write("static const unsigned char font5x7[64][7] = {\n")
    for code in range(32, 96):
        rows = [int(r.replace("#", "1").replace(".", "0"), 2) for r in font.G[chr(code)].split("|")]
        f.write("  {" + ",".join(str(r) for r in rows) + "},\n")
    f.write("};\n")
PY
arm-none-eabi-gcc -mcpu=arm7tdmi -mthumb -mthumb-interwork -mlong-calls -O2 -Wall \
    -ffreestanding -fno-tree-loop-distribute-patterns -nostdlib -nostartfiles \
    -T gba/gba.ld -Ibuild -o $T/gba.elf gba/crt0.s gba/main.c $T/assets.s -lgcc
arm-none-eabi-objcopy -O binary $T/gba.elf $T/gba_template.bin
python3 tools/gbafix.py $T/gba_template.bin "JUKEBOX"
ASSETS=$(arm-none-eabi-nm $T/gba.elf | awk '/ assets$/ {print $1}')
python3 - "$ASSETS" <<'PY'
import base64, sys
off = int(sys.argv[1], 16) - 0x08000000
gba = open("build/template/gba_template.bin", "rb").read()
gba = gba + bytes(off - len(gba))          # the page appends the assets at this offset
assert len(gba) == off
gb = open("build/template/gb_template.bin", "rb").read()
src = open("web/app.html").read()
import json; sys.path.insert(0, "tools"); import font
src = src.replace("__FONT__", json.dumps(font.G))
import re, base64
db = bytes(int(h, 16) for h in re.findall(r"\$([0-9A-Fa-f]{2})", open("build/font.inc").read().split("FontTiles:")[1]))
src = src.replace("__GB_TILES__", base64.b64encode(db[:78 * 16]).decode())
src = src.replace("__GB_TEMPLATE__", base64.b64encode(gb).decode()).replace("__GBA_TEMPLATE__", base64.b64encode(gba).decode())
open("web/index.html", "w").write(src)
print("templates: GB", len(gb), "bytes, GBA", len(gba), "bytes")
PY
