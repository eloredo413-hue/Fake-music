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

## Make a ROM in your browser
Open `web/index.html` in a browser, drop in MP3s (and optionally a cover image per song), pick
Game Boy / Color or Game Boy Advance and press **Build ROM**. Titles, artists and embedded album
art are read from the MP3 tags. Everything runs locally in the page; nothing is uploaded.

The page can be installed as an app (Chrome/Edge: the install icon in the address bar, or the
Install button on the page) when it's served over HTTPS, e.g. from GitHub Pages. Once installed it
works offline.

`web/app.html` is the source; `web/make_templates.sh` builds the player code (without any songs)
and puts it into `web/index.html`. The Game Boy player reads its song list from a fixed block at
$2400, so the page only has to fill in that block and add the audio banks.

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

## Game Boy Advance version
`gba/` is a separate player for the GBA, written in C, styled like a 2001 desktop media player:
brushed-metal panels, a green LCD with a scrolling title, a playlist, a green-yellow-red spectrum
analyzer, full-color 112x112 covers, and transport buttons that press in with the GBA's buttons.

![GBA](screenshot_gba.png)

| Button | Does |
|---|---|
| Up / Down | choose a song (the list scrolls) |
| A | play the selected song |
| B | stop / back from the visualizer |
| Start | pause / resume |
| Select | play mode |
| L | restart the song (or previous song in the first 3 s) |
| R | next song |
| Left / Right | open the visualizer; there, skip 5 s (hold to keep skipping) |

    ./build_gba.sh volumes/gba1.json       # -> Jukebox_GBA_Volume_1.gba (up to 32 MB)
    ./build_gba.sh volumes/gba1.json 16    # -> Jukebox_GBA_Volume_1_16MB_fast.gba

Needs gcc and `arm-none-eabi-gcc` as well. `volumes/gba1.json` and `gba2.json` hold up to 24 songs
each (here: Game Boy volumes 1-2 and 3-5). Audio is 4-bit IMA ADPCM (`gba/adpcm_enc.c`) decoded
to 8 bits with noise shaping, at the highest rate up to 32768 Hz that fits; a timer interrupt feeds
the Direct Sound FIFO 16 samples at a time. ROMs aren't padded, so the size is just the data.
`tools/gbafix.py` writes the header the GBA's boot check needs.
