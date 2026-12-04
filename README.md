# Game Boy Jukebox

A Game Boy ROM (`jukebox.gb`, MBC5, 8 MiB) that plays full songs converted from MP3s, with a menu.

![screenshot](screenshot.png)

## Controls
| Button | Action |
|---|---|
| Up / Down | choose a song |
| A | play the selected song |
| B | stop |
| Start | pause / resume (plays the selected song when stopped) |
| Left / Right | volume (4 levels) |
| Select | play mode: LOOP ALL, REPEAT ONE, SHUFFLE, PLAY ONCE |

## How the audio works
* Songs are mono, 8192 Hz, 4 bits per sample (about 4 KB per second), so about 34 minutes fit in 8 MiB.
* Channel 3 outputs a constant level. A timer interrupt fires 8192 times a second and writes the
  master-volume register NR50, so the volume *is* the waveform. Left and right (1-8 each) are set
  separately, which gives 15 output levels.
* `tools/convert.py` decodes, normalises and soft-clips the MP3s, then quantises them with noise shaping.
  It also builds the NR50 lookup tables (one set per volume level).

## Building
Needs Python 3 with numpy, ffmpeg and [RGBDS](https://rgbds.gbdev.io/) (0.9+).

1. Put the MP3s in `music/` and list them in `songs.json` (names in CAPITALS: up to 18 characters
   for the list, 20 for the title and artist).
2. Run `./build.sh`.

The MP3s and the built ROM are not committed, because the songs are copyrighted.
