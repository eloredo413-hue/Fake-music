# Game Boy Jukebox

Game Boy ROMs (MBC5) that play full songs converted from MP3s, with a menu, pixel album art and a
spectrum visualizer. Each "volume" is one ROM with up to 7 songs.

The ROMs are `.gbc` files that work on every model. On a Game Boy Color (or Advance) the album
art is in color, the menu has a colored header, progress bar and playing-song highlight, and the
visualizer bars go from green to red. On an original Game Boy everything is in 4 shades of grey.
The Color has the same sound chip, so the audio is the same on both.

![screenshot](screenshot.png) ![Game Boy Color](screenshot_color.png)

## Controls
| Button | Album art view | Visualizer view |
|---|---|---|
| Up / Down | choose a song | choose a song |
| A | play the selected song | play the selected song |
| B | stop | back to the album art |
| Left / Right | open the visualizer | skip back / forward 5 s (hold to keep skipping) |
| Start | pause / resume | pause / resume |
| Select | play mode: LOOP ALL, REPEAT 1, SHUFFLE, ONCE | same |

## Building
Needs Python 3 with numpy and Pillow, ffmpeg and [RGBDS](https://rgbds.gbdev.io/) (0.9+).

    ./build.sh volumes/vol1.json        # -> Jukebox_Volume_1.gbc, ROM size from the JSON (8 MB)
    ./build.sh volumes/vol1.json 4      # -> Jukebox_Volume_1_4MB_fast.gbc

A volume file names the header text, ROM size and songs. Each song has an MP3, cover art
(optional; songs without one get a text placeholder; the covers used came from
the iTunes artwork search at https://bendodson.com/projects/itunes-artwork-finder/), a list name (up to 18 characters) and a
title and artist. The title and artist are word-wrapped into 4 lines of 12 characters. Text must be
capitals, digits and basic punctuation.

### ROM size vs. sound quality
The converter picks the highest sample rate whose data fits the ROM size: 262144/N Hz, with at most
8192 Hz. A flash cart that erases and rewrites its memory takes time in proportion to the ROM size,
so a 4 MB ROM loads in about half the time of an 8 MB one, at roughly half the sample rate.

## How it works
* Color covers (`tools/cover.py`): every 8x8 tile of the 56x56 picture uses one of 6 palettes of
  4 colors; the palettes are found by clustering, then each pixel is dithered within its tile's
  palette. They are stored next to the audio and copied in a few bytes at a time when a song starts.
  The original Game Boy gets its own grey version of each cover.
* Channel 3 outputs a constant level. A timer interrupt writes the master-volume register NR50 once
  per sample, so the volume *is* the waveform. Left and right (1-8 each) are set separately, which
  gives 15 output levels. This behaves the same on every Game Boy model.
* Audio is 4 bits per sample: compressed for loudness (about +4 dB), soft-clipped and noise-shaped
  (`tools/convert.py`). Set `"loudness": 0` in a volume file for the gentler original mastering.
* The visualizer is precomputed: 14 log-spaced bands about 30 times a second, stored after the
  audio and read from ROM in step with playback.
* Album art is 56x56 pixels in 4 shades, with error-diffusion dithering (`tools/cover.py`).

The MP3s, cover art and built ROMs are not committed, because they are copyrighted.
