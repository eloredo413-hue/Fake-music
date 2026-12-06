#!/bin/sh
# Build one jukebox volume.
#   ./build.sh volumes/vol1.json        -> Jukebox_Volume_1.gb (ROM size from the JSON, default 8 MB)
#   ./build.sh volumes/vol1.json 4      -> Jukebox_Volume_1_4MB_fast.gb (faster to flash, lower quality)
# Needs: python3 + numpy + Pillow, ffmpeg, RGBDS (rgbasm/rgblink/rgbfix) on PATH.
set -e
cd "$(dirname "$0")"
VOL="$1"; SIZE="$2"
NAME=$(basename "$VOL" .json)
NUM=$(echo "$NAME" | tr -cd 0-9)
OUT="Jukebox_Volume_${NUM}${SIZE:+_${SIZE}MB_fast}.gbc"
B="build/${NAME}${SIZE:+_${SIZE}mb}"
mkdir -p "$B"
[ -f build/font.inc ] || python3 tools/font.py build/font.inc
python3 tools/convert.py "$VOL" "$B" $SIZE
rgbasm -I "$B/" -I build/ -o "$B/main.o" src/main.asm
rgblink -n "$B/jukebox.sym" -o "$OUT" "$B/main.o"
TITLE="JUKEBOX VOL $NUM"
rgbfix -v -c -p 0xFF -m MBC5 -t "$TITLE" "$OUT"
ls -l "$OUT"
