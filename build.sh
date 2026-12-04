#!/bin/sh
# Build one jukebox volume.
#   ./build.sh volumes/vol1.json        -> jukebox_vol1.gb (ROM size from the JSON, default 8 MB)
#   ./build.sh volumes/vol1.json 4      -> jukebox_vol1_4mb.gb (smaller = faster to flash, lower quality)
# Needs: python3 + numpy + Pillow, ffmpeg, RGBDS (rgbasm/rgblink/rgbfix) on PATH.
set -e
cd "$(dirname "$0")"
VOL="$1"; SIZE="$2"
NAME=$(basename "$VOL" .json)
OUT="jukebox_${NAME}${SIZE:+_${SIZE}mb}.gb"
B="build/${NAME}${SIZE:+_${SIZE}mb}"
mkdir -p "$B"
python3 tools/font.py build/font.inc
python3 tools/convert.py "$VOL" "$B" $SIZE
rgbasm -I "$B/" -I build/ -o "$B/main.o" src/main.asm
rgblink -n "$B/jukebox.sym" -o "$OUT" "$B/main.o"
TITLE=$(echo "JUKEBOX $NAME" | tr a-z A-Z | cut -c1-15)
rgbfix -v -p 0xFF -m MBC5 -t "$TITLE" "$OUT"
ls -l "$OUT"
