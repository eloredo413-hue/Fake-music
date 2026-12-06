#!/bin/sh
# Build one jukebox volume for the Game Boy Advance.
#   ./build_gba.sh volumes/gba1.json       -> Jukebox_GBA_Volume_1.gba (up to 32 MB, best quality that fits)
#   ./build_gba.sh volumes/gba1.json 16    -> Jukebox_GBA_Volume_1_16MB_fast.gba (faster to flash)
# Needs: python3 + numpy + Pillow, ffmpeg, gcc, arm-none-eabi-gcc.
set -e
cd "$(dirname "$0")"
VOL="$1"; SIZE="$2"
NAME=$(basename "$VOL" .json)
NUM=$(echo "$NAME" | tr -cd 0-9)
OUT="Jukebox_GBA_Volume_${NUM}${SIZE:+_${SIZE}MB_fast}.gba"
B="build/gba_${NAME}${SIZE:+_${SIZE}mb}"
mkdir -p "$B"
gcc -O2 -o build/adpcm_enc gba/adpcm_enc.c
python3 tools/gba_convert.py "$VOL" "$B" $SIZE
arm-none-eabi-gcc -mcpu=arm7tdmi -mthumb -mthumb-interwork -mlong-calls -O2 -Wall \
    -ffreestanding -fno-tree-loop-distribute-patterns -nostdlib -nostartfiles \
    -T gba/gba.ld -Ibuild -o "$B/jukebox.elf" gba/crt0.s gba/main.c "$B/assets.s" -lgcc
arm-none-eabi-objcopy -O binary "$B/jukebox.elf" "$OUT"
python3 tools/gbafix.py "$OUT" "JUKEBOX V$NUM"
ls -l "$OUT"
