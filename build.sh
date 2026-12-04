#!/bin/sh
# Build jukebox.gb from the MP3s listed in songs.json.
# Needs: python3 + numpy, ffmpeg, RGBDS (rgbasm/rgblink/rgbfix) on PATH.
set -e
cd "$(dirname "$0")"
mkdir -p build
python3 tools/font.py
[ -f build/audio.bin ] && [ build/audio.bin -nt songs.json ] || python3 tools/convert.py songs.json
rgbasm -o build/main.o src/main.asm
rgblink -n build/jukebox.sym -o jukebox.gb build/main.o
rgbfix -v -p 0xFF -m MBC5 -t "GB JUKEBOX" jukebox.gb
ls -l jukebox.gb
