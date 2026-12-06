; =====================================================================
;  GAME BOY JUKEBOX
;  Streams 4-bit PCM using "master volume" playback: channel 3 outputs a
;  constant level, and a timer interrupt writes a new value to NR50
;  (master volume, left and right separately) for every sample. That
;  works the same on every Game Boy model and accurate emulator.
;  Songs live in ROM banks 1..N of an MBC5 cartridge (up to 8 MiB).
;  The data, sample rate, cover art and text come from tools/convert.py.
; =====================================================================

; ---- Hardware registers -------------------------------------------
DEF rP1    EQU $FF00
DEF rDIV   EQU $FF04
DEF rTIMA  EQU $FF05
DEF rTMA   EQU $FF06
DEF rTAC   EQU $FF07
DEF rIF    EQU $FF0F
DEF rNR12  EQU $FF12
DEF rNR22  EQU $FF17
DEF rNR30  EQU $FF1A
DEF rNR32  EQU $FF1C
DEF rNR33  EQU $FF1D
DEF rNR34  EQU $FF1E
DEF rNR42  EQU $FF21
DEF rNR50  EQU $FF24
DEF rNR51  EQU $FF25
DEF rNR52  EQU $FF26
DEF rWAVE  EQU $FF30
DEF rLCDC  EQU $FF40
DEF rSTAT  EQU $FF41
DEF rSCY   EQU $FF42
DEF rSCX   EQU $FF43
DEF rLY    EQU $FF44
DEF rBGP   EQU $FF47
DEF rIE    EQU $FFFF
DEF rVBK   EQU $FF4F        ; Game Boy Color: VRAM bank (1 = tile attributes)
DEF rBCPS  EQU $FF68        ; Game Boy Color: background palette index
DEF rBCPD  EQU $FF69        ; Game Boy Color: background palette data

DEF IEF_VBLANK EQU %001
DEF IEF_TIMER  EQU %100
DEF WAVE_FREQ  EQU 1792     ; any value works: the wave is constant

; Joypad bits (wJoyHeld / wJoyNew)
DEF PAD_A      EQU 0
DEF PAD_B      EQU 1
DEF PAD_SELECT EQU 2
DEF PAD_START  EQU 3
DEF PAD_RIGHT  EQU 4
DEF PAD_LEFT   EQU 5
DEF PAD_UP     EQU 6
DEF PAD_DOWN   EQU 7

; Tiles (ASCII 32..95 map to tiles 0..63)
DEF T_SPACE  EQU 0
DEF T_ZERO   EQU "0" - 32
DEF T_COLON  EQU ":" - 32
DEF T_SLASH  EQU "/" - 32
DEF T_NOTE   EQU 64
DEF T_PLAY   EQU 65
DEF T_PAUSE  EQU 66
DEF T_STOP   EQU 67
DEF T_CURSOR EQU 68
DEF T_BAR0   EQU 69         ; 69..77 = progress bar, 0..8 columns filled
DEF T_HEADER EQU 78         ; header letters (from songs.inc)
DEF T_COVER  EQU 96         ; 49 tiles of cover art
DEF T_VIZ    EQU 160        ; 81 tiles: T_VIZ + left*9 + right

DEF STATE_STOP  EQU 0
DEF STATE_PLAY  EQU 1
DEF STATE_PAUSE EQU 2
DEF NUM_MODES   EQU 4
DEF SONG_ENTRY_SIZE EQU 32
DEF SKIP_SECS EQU 5        ; seconds per skip in the visualizer view

; Screen layout
DEF ROW_LIST  EQU 2
DEF ROW_ART   EQU 10        ; art / visualizer: 7x7 tiles at column 0
DEF COL_INFO  EQU 8         ; right-hand panel, 12 columns wide
DEF ROW_TIME  EQU 14
DEF ROW_BAR   EQU 15
DEF ROW_MODE  EQU 16

MACRO vaddr ; x, y
    ld hl, $9800 + (\2) * 32 + (\1)
ENDM

; ---- Per-volume data: a fixed block at $2400 (tools/convert.py, web/index.html)
DEF VolNumSongs EQU $2400
DEF VolTMA      EQU $2401
DEF VolBPS      EQU $2402   ; blocks per second (16-bit)
DEF VolVizK     EQU $2404   ; blocks per visualizer frame
DEF SongTable   EQU $2410
DEF HeaderMap   EQU $2734
DEF HeaderTiles EQU $2748
DEF HEADER_TILES_SIZE EQU 18 * 16
DEF COLOR_COVER_SIZE EQU 896
DEF NR50_CENTER EQU $33

; cp NUM_SONGS, without touching registers other than flags
MACRO cp_num
    push hl
    ld hl, VolNumSongs
    cp [hl]
    pop hl
ENDM

INCLUDE "songs.inc"
INCLUDE "font.inc"
INCLUDE "banks.asm"

; ---- Variables ------------------------------------------------------
SECTION "HRAM vars", HRAM
hPtrLo:     ds 1
hPtrHi:     ds 1
hBankLo:    ds 1
hBankHi:    ds 1
hRemL:      ds 1   ; blocks left to play (24-bit)
hRemM:      ds 1
hRemH:      ds 1
hSub:       ds 1   ; blocks until the next second
hSecTick:   ds 1   ; incremented once per second of playback
hPixCntL:   ds 1   ; blocks until the progress bar grows a pixel
hPixCntH:   ds 1
hPixRelL:   ds 1
hPixRelH:   ds 1
hPixel:     ds 1   ; progress in pixels (0..96)
hVizCnt:    ds 1   ; blocks until the next visualizer frame
hVizFrameL: ds 1   ; visualizer frame number (16-bit)
hVizFrameH: ds 1
hEnded:     ds 1   ; set by the ISR when the song finishes
hVBlank:    ds 1
hHalf:      ds 1   ; 1 = high nibble was just played
hCount:     ds 1   ; scratch
hEnd:
hCGB:       ds 1   ; 1 on a Game Boy Color / Advance (not cleared at start)

SECTION "WRAM vars", WRAM0
wJoyHeld:   ds 1
wJoyNew:    ds 1
wCursor:    ds 1
wPlaying:   ds 1
wState:     ds 1
wView:      ds 1   ; 0 = album art, 1 = visualizer
wMode:      ds 1
wLastSec:   ds 1
wSecBCD:    ds 1
wMinBCD:    ds 1
wTotMin:    ds 1
wTotSec:    ds 1
wLastPixel: ds 1
wRand:      ds 1
wVizL:      ds 1   ; visualizer data of the current song (ROM offset)
wVizM:      ds 1
wVizH:      ds 1
wLastVizL:  ds 1
wLastVizH:  ds 1
wRepeat:    ds 1   ; frames Left/Right has been held (skip auto-repeat)
wElapsed:   ds 2   ; seconds played, binary
wTotalSecs: ds 2
wRemTotal:  ds 3   ; blocks in the song - 1
wPixRel:    ds 2
wStart:     ds 3   ; ROM offset of the song's audio
wMulA:      ds 3   ; scratch for Seek
wP:         ds 3
wNewRem:    ds 3
wOff:       ds 3
wDivN:      ds 3
wPixRelSave: ds 2
wPixelSave: ds 1
wVizCntSave: ds 1
wVizRaw:    ds 8   ; 14 levels, 4 bits each
wHeights:   ds 14  ; bar heights in pixels
wSrc:       ds 3   ; ROM offset being copied (colour cover)
wEnd:
wColor:     ds COLOR_COVER_SIZE ; colour cover: tiles, attributes, palettes

; ---- Vectors ----------------------------------------------------------
SECTION "VBlank vector", ROM0[$40]
    push af
    ld a, 1
    ldh [hVBlank], a
    pop af
    reti

SECTION "Timer vector", ROM0[$50]
    jp TimerISR

SECTION "Header", ROM0[$100]
    nop
    jp Start
    ds $150 - @, 0

; ---- Audio streaming interrupt (once per sample) -----------------------
SECTION "Timer ISR", ROM0
TimerISR:
    push af
    push hl
    ldh a, [hPtrLo]
    ld l, a
    ldh a, [hPtrHi]
    ld h, a
    ld l, [hl]              ; l = current data byte
    ldh a, [hHalf]
    xor 1
    ldh [hHalf], a
    jr z, .lowNibble
    ld h, HIGH(Nr50Lut)     ; page: byte -> NR50 for the high nibble
    ld a, [hl]
.outHigh
    ldh [rNR50], a
    pop hl
    pop af
    reti

.lowNibble
    ld h, HIGH(Nr50Lut) + 1 ; page: byte -> NR50 for the low nibble
    ld a, [hl]
.outLow
    ldh [rNR50], a
    ldh a, [hPtrLo]
    inc a
    ldh [hPtrLo], a
    and $0F
    jp nz, .done            ; still inside the 16-byte block
    ; ---- end of a block ----
    ldh a, [hPtrLo]
    and a
    jr nz, .samePage
    ldh a, [hPtrHi]
    inc a
    cp $80
    jr nz, .storeHi
    ldh a, [hBankLo]        ; crossed into the next ROM bank
    inc a
    ldh [hBankLo], a
    ld [$2000], a
    jr nz, .bankDone
    ld a, 1
    ldh [hBankHi], a
    ld [$3000], a
.bankDone
    ld a, $40
.storeHi
    ldh [hPtrHi], a
.samePage
    ldh a, [hRemL]
    sub 1
    ldh [hRemL], a
    jr nc, .clock
    ldh a, [hRemM]
    sub 1
    ldh [hRemM], a
    jr nc, .clock
    ldh a, [hRemH]
    sub 1
    ldh [hRemH], a
    jr nc, .clock
    ; song finished: stop the timer and tell the main loop
    xor a
    ldh [rTAC], a
    ldh a, [rIE]
    and ~IEF_TIMER
    ldh [rIE], a
    ld a, NR50_CENTER
    ldh [rNR50], a
    ld a, 1
    ldh [hEnded], a
    jr .done
.clock
    ldh a, [hSub]
    dec a
    jr nz, .storeSub
    ldh a, [hSecTick]
    inc a
    ldh [hSecTick], a
    ld a, [VolBPS]          ; 0 means 256
.storeSub
    ldh [hSub], a
    ldh a, [hVizCnt]
    dec a
    jr nz, .storeViz
    ldh a, [hVizFrameL]
    inc a
    ldh [hVizFrameL], a
    jr nz, .vizReload
    ldh a, [hVizFrameH]
    inc a
    ldh [hVizFrameH], a
.vizReload
    ld a, [VolVizK]
.storeViz
    ldh [hVizCnt], a
    ldh a, [hPixCntL]
    sub 1
    ldh [hPixCntL], a
    ld l, a
    ldh a, [hPixCntH]
    sbc 0
    ldh [hPixCntH], a
    or l
    jr nz, .done
    ldh a, [hPixRelL]
    ldh [hPixCntL], a
    ldh a, [hPixRelH]
    ldh [hPixCntH], a
    ldh a, [hPixel]
    inc a
    ldh [hPixel], a
.done
    pop hl
    pop af
    reti

; ---- Startup ------------------------------------------------------------
SECTION "Main", ROM0
Start:
    di
    cp $11                  ; the boot ROM leaves a = $11 on a Game Boy Color
    ld a, 0
    jr nz, .notCGB
    inc a
.notCGB
    ldh [hCGB], a
    ld sp, $E000
    xor a
    ldh [rIE], a
.waitVBlank
    ldh a, [rLY]
    cp 144
    jr c, .waitVBlank
    xor a
    ldh [rLCDC], a

    ; sound: channel 3 holds a constant level, routed to both sides
    ld a, $80
    ldh [rNR52], a
    xor a
    ldh [rNR12], a
    ldh [rNR22], a
    ldh [rNR42], a
    ldh [rNR30], a
    ld a, NR50_CENTER
    ldh [rNR50], a
    ld a, $FF
    ld c, LOW(rWAVE)
.wave
    ldh [c], a
    inc c
    bit 6, c                ; until $FF40
    jr z, .wave
    ld a, $44
    ldh [rNR51], a
    ld a, $20               ; 100% output level
    ldh [rNR32], a
    ld a, LOW(WAVE_FREQ)
    ldh [rNR33], a
    ld a, $80
    ldh [rNR30], a          ; DAC on
    ld a, $80 | HIGH(WAVE_FREQ)
    ldh [rNR34], a          ; trigger; plays (the same level) forever

    ; tiles
    ld hl, $8000
    ld de, FontTiles
    ld bc, FontTilesEnd - FontTiles
    call MemCopy
    ld hl, $8000 + T_HEADER * 16
    ld de, HeaderTiles
    ld bc, HEADER_TILES_SIZE
    call MemCopy
    ld hl, $8000 + T_VIZ * 16
    ld de, VizTiles
    ld bc, VizTilesEnd - VizTiles
    call MemCopy
    ld hl, $9800
    ld bc, $400
.clear
    xor a
    ld [hl+], a
    dec bc
    ld a, b
    or c
    jr nz, .clear

    ; variables
    ld hl, wJoyHeld
    ld b, wEnd - wJoyHeld
    xor a
.clrVars
    ld [hl+], a
    dec b
    jr nz, .clrVars
    ld c, LOW(hPtrLo)
    ld b, hEnd - hPtrLo
.clrHram
    ldh [c], a
    inc c
    dec b
    jr nz, .clrHram
    dec a
    ld [wLastPixel], a
    ld a, 1
    ld [$2000], a
    xor a
    ld [$3000], a

    call InitColors
    call DrawStatic
    xor a
    call LoadCover          ; show the first song's cover until one is played

    ld a, %11100100
    ldh [rBGP], a
    xor a
    ldh [rSCX], a
    ldh [rSCY], a
    ld a, %10010001         ; LCD on, BG on, tiles at $8000
    ldh [rLCDC], a
    ld a, IEF_VBLANK
    ldh [rIE], a
    xor a
    ldh [rIF], a
    ei

MainLoop:
    halt
    ldh a, [hVBlank]
    and a
    jr z, MainLoop
    xor a
    ldh [hVBlank], a
    ld a, [wRand]
    inc a
    ld [wRand], a
    call ReadJoypad
    call HandleInput
    call CheckEnded
    call UpdateTime
    call UpdateProgress
    call UpdateViz
    jr MainLoop

; ---- Input -----------------------------------------------------------------
ReadJoypad:
    ld a, $20               ; d-pad
    ldh [rP1], a
    ldh a, [rP1]
    ldh a, [rP1]
    cpl
    and $0F
    swap a
    ld b, a
    ld a, $10               ; buttons
    ldh [rP1], a
REPT 6
    ldh a, [rP1]
ENDR
    cpl
    and $0F
    or b
    ld b, a
    ld a, $30
    ldh [rP1], a
    ld a, [wJoyHeld]
    xor b
    and b
    ld [wJoyNew], a
    ld a, b
    ld [wJoyHeld], a
    ret

HandleInput:
    ld a, [wJoyNew]
    bit PAD_UP, a
    call nz, CursorUp
    ld a, [wJoyNew]
    bit PAD_DOWN, a
    call nz, CursorDown
    ld a, [wJoyNew]
    bit PAD_A, a
    call nz, PlayCursor
    ld a, [wJoyNew]
    bit PAD_B, a
    call nz, PressB
    ld a, [wJoyNew]
    bit PAD_START, a
    call nz, TogglePause
    call HandleLeftRight
    ld a, [wJoyNew]
    bit PAD_SELECT, a
    call nz, NextMode
    ret

CursorUp:
    call EraseCursor
    ld a, [wCursor]
    and a
    jr nz, .dec
    ld a, [VolNumSongs]
.dec
    dec a
    ld [wCursor], a
    jp DrawCursor

CursorDown:
    call EraseCursor
    ld a, [wCursor]
    inc a
    cp_num
    jr c, .ok
    xor a
.ok
    ld [wCursor], a
    jp DrawCursor

PlayCursor:
    ld a, [wCursor]
    jp PlaySong

; Album art view: Left/Right open the visualizer, B stops.
; Visualizer view: Left/Right skip back/forward (hold to keep skipping),
; B goes back to the album art.
PressB:
    ld a, [wView]
    and a
    jp z, StopSong
    xor a
    ld [wView], a
    call DrawHelp
    jp DrawArt

HandleLeftRight:
    ld a, [wView]
    and a
    jr nz, .visualizer
    ld a, [wJoyNew]
    and (1 << PAD_LEFT) | (1 << PAD_RIGHT)
    ret z
    ld a, 1
    ld [wView], a
    call DrawHelp
    jp DrawArt
.visualizer
    ld a, [wJoyHeld]
    and (1 << PAD_LEFT) | (1 << PAD_RIGHT)
    ld b, a
    jr nz, .held
    ld [wRepeat], a
    ret
.held
    ld a, [wJoyNew]
    and b
    jr nz, .fresh
    ld a, [wRepeat]         ; held: repeat after 24 frames, then every 6
    inc a
    ld [wRepeat], a
    cp 24
    ret c
    ld a, 18
    ld [wRepeat], a
    jr .fire
.fresh
    xor a
    ld [wRepeat], a
.fire
    bit PAD_RIGHT, b
    ld a, SKIP_SECS
    jr nz, Seek
    ld a, -SKIP_SECS
    ; fall through

; ---- Seek: a = signed number of seconds to move ------------------------------
Seek:
    ld b, a
    ld a, [wState]
    and a
    ret z                   ; nothing playing
    ; new elapsed time, clamped to 0 .. total-1
    ld a, [wElapsed]
    ld l, a
    ld a, [wElapsed + 1]
    ld h, a
    ld a, b
    ld e, a
    rlca
    sbc a, a
    ld d, a
    add hl, de
    bit 7, h
    jr z, .notNegative
    ld hl, 0
.notNegative
    ld a, [wTotalSecs]
    ld e, a
    ld a, [wTotalSecs + 1]
    ld d, a
    ld a, l
    sub e
    ld a, h
    sbc d
    jr c, .inSong
    dec de
    ld h, d
    ld l, e
.inSong
    ld a, l
    ld [wElapsed], a
    ld [wMulA], a
    ld a, h
    ld [wElapsed + 1], a
    ld [wMulA + 1], a
    xor a
    ld [wMulA + 2], a
    ; P = seconds * blocks per second, at most the last block
    ld a, [VolBPS]
    ld c, a
    ld a, [VolBPS + 1]
    ld b, a
    call Mul24x16
    ld hl, wP
    ld a, [wRemTotal]
    sub [hl]
    ld [wNewRem], a
    inc hl
    ld a, [wRemTotal + 1]
    sbc [hl]
    ld [wNewRem + 1], a
    inc hl
    ld a, [wRemTotal + 2]
    sbc [hl]
    ld [wNewRem + 2], a
    jr nc, .pInRange
    ld hl, wP
    ld de, wRemTotal
    ld bc, 3
    call MemCopy
    xor a
    ld [wNewRem], a
    ld [wNewRem + 1], a
    ld [wNewRem + 2], a
.pInRange
    ; ROM offset = start + P * 16
    ld hl, wOff
    ld de, wP
    ld bc, 3
    call MemCopy
    ld b, 4
.shift
    ld hl, wOff
    sla [hl]
    inc hl
    rl [hl]
    inc hl
    rl [hl]
    dec b
    jr nz, .shift
    ld hl, wStart
    ld a, [wOff]
    add [hl]
    ld [wOff], a
    inc hl
    ld a, [wOff + 1]
    adc [hl]
    ld [wOff + 1], a
    inc hl
    ld a, [wOff + 2]
    adc [hl]
    ld [wOff + 2], a
    ; progress bar: pixel = P / pixRel, counter = pixRel - remainder
    call CopyPToDiv
    ld a, [wPixRel]
    ld c, a
    ld a, [wPixRel + 1]
    ld b, a
    call Div24x16
    ld a, [wPixRel]
    sub l
    ld [wPixRelSave], a
    ld a, [wPixRel + 1]
    sbc h
    ld [wPixRelSave + 1], a
    ld a, [wDivN]
    ld [wPixelSave], a
    ; visualizer: frame = P / VIZ_K, counter = VIZ_K - remainder
    call CopyPToDiv
    ld a, [VolVizK]
    ld c, a
    ld b, 0
    call Div24x16
    ld a, [VolVizK]
    sub l
    ld [wVizCntSave], a
    ; clock: minutes and seconds as BCD
    ld a, [wElapsed]
    ld l, a
    ld a, [wElapsed + 1]
    ld h, a
    ld b, 0
.minutes
    ld a, l
    sub 60
    ld e, a
    ld a, h
    sbc 0
    jr c, .gotMinutes
    ld h, a
    ld l, e
    inc b
    jr .minutes
.gotMinutes
    push bc
    ld a, l
    call ToBCD
    ld [wSecBCD], a
    pop bc
    ld a, b
    call ToBCD
    ld [wMinBCD], a

    ; hand everything to the audio ISR at once
    ld a, [wOff + 1]
    rlca
    rlca
    and 3
    ld d, a
    ld a, [wOff + 2]
    add a, a
    add a, a
    or d
    ld d, a                 ; bank, low 8 bits
    ld a, [wOff + 2]
    rlca
    rlca
    and 1
    ld e, a                 ; bank, bit 8
    ld a, [wOff + 1]
    and $3F
    or $40
    ld h, a
    ld a, [wOff]
    ld l, a
    di
    ld a, d
    ldh [hBankLo], a
    ld [$2000], a
    ld a, e
    ldh [hBankHi], a
    ld [$3000], a
    ld a, l
    ldh [hPtrLo], a
    ld a, h
    ldh [hPtrHi], a
    ld a, [wNewRem]
    ldh [hRemL], a
    ld a, [wNewRem + 1]
    ldh [hRemM], a
    ld a, [wNewRem + 2]
    ldh [hRemH], a
    ld a, [wPixelSave]
    ldh [hPixel], a
    ld a, [wPixRelSave]
    ldh [hPixCntL], a
    ld a, [wPixRelSave + 1]
    ldh [hPixCntH], a
    ld a, [wDivN]
    ldh [hVizFrameL], a
    ld a, [wDivN + 1]
    ldh [hVizFrameH], a
    ld a, [wVizCntSave]
    ldh [hVizCnt], a
    ld a, [VolBPS]
    ldh [hSub], a
    xor a
    ldh [hSecTick], a
    ldh [hHalf], a
    ei
    ld [wLastSec], a
    dec a
    ld [wLastPixel], a
    ld [wLastVizL], a
    ld [wLastVizH], a
    call DrawTime
    jp UpdateProgress

CopyPToDiv:
    ld hl, wDivN
    ld de, wP
    ld bc, 3
    jp MemCopy

; a (0..99) -> BCD
ToBCD:
    ld c, 0
.tens
    sub 10
    jr c, .done
    inc c
    jr .tens
.done
    add a, 10
    ld b, a
    ld a, c
    swap a
    or b
    ret

; wP = wMulA (24-bit) * bc
Mul24x16:
    xor a
    ld [wP], a
    ld [wP + 1], a
    ld [wP + 2], a
    ld d, 16
.loop
    srl b
    rr c
    jr nc, .noAdd
    ld hl, wMulA
    ld a, [wP]
    add [hl]
    ld [wP], a
    inc hl
    ld a, [wP + 1]
    adc [hl]
    ld [wP + 1], a
    inc hl
    ld a, [wP + 2]
    adc [hl]
    ld [wP + 2], a
.noAdd
    ld hl, wMulA
    sla [hl]
    inc hl
    rl [hl]
    inc hl
    rl [hl]
    dec d
    jr nz, .loop
    ret

; wDivN (24-bit) / bc -> quotient in wDivN, remainder in hl
Div24x16:
    ld hl, 0
    ld a, 24
    ldh [hCount], a
.loop
    ld a, [wDivN]
    add a, a
    ld [wDivN], a
    ld a, [wDivN + 1]
    adc a, a
    ld [wDivN + 1], a
    ld a, [wDivN + 2]
    adc a, a
    ld [wDivN + 2], a
    rl l
    rl h
    ld a, l
    sub c
    ld e, a
    ld a, h
    sbc b
    jr c, .noSub
    ld h, a
    ld l, e
    ld a, [wDivN]
    or 1
    ld [wDivN], a
.noSub
    ldh a, [hCount]
    dec a
    ldh [hCount], a
    jr nz, .loop
    ret

DrawHelp:
    vaddr 0, 17
    ld de, HelpStr
    ld a, [wView]
    and a
    jr z, .print
    ld de, HelpVizStr
.print
    jp PrintStr

NextMode:
    ld a, [wMode]
    inc a
    cp NUM_MODES
    jr c, .ok
    xor a
.ok
    ld [wMode], a
    jp DrawMode

; ---- Playback control -------------------------------------------------------
HaltAudio:
    di
    xor a
    ldh [rTAC], a
    ldh a, [rIE]
    and ~IEF_TIMER
    ldh [rIE], a
    ld a, NR50_CENTER
    ldh [rNR50], a
    reti                    ; = ei + ret

StartTimer:
    di
    ld a, [VolTMA]
    ldh [rTMA], a
    ldh [rTIMA], a
    ldh a, [rIF]
    and ~IEF_TIMER
    ldh [rIF], a
    ldh a, [rIE]
    or IEF_TIMER
    ldh [rIE], a
    ld a, %101              ; enabled, 262144 Hz clock
    ldh [rTAC], a
    reti

; a = song index
PlaySong:
    ld [wPlaying], a
    push af
    call HaltAudio
    pop af
    call GetEntry
    ld a, [hl+]
    ldh [hBankLo], a
    ld [$2000], a
    ld a, [hl+]
    ldh [hBankHi], a
    ld [$3000], a
    ld a, [hl+]
    ldh [hPtrLo], a
    ld a, [hl+]
    ldh [hPtrHi], a
    ld a, [hl+]
    ldh [hRemL], a
    ld [wRemTotal], a
    ld a, [hl+]
    ldh [hRemM], a
    ld [wRemTotal + 1], a
    ld a, [hl+]
    ldh [hRemH], a
    ld [wRemTotal + 2], a
    ld a, [hl+]
    ldh [hPixRelL], a
    ldh [hPixCntL], a
    ld [wPixRel], a
    ld a, [hl+]
    ldh [hPixRelH], a
    ldh [hPixCntH], a
    ld [wPixRel + 1], a
    ld a, [hl+]
    ld [wTotMin], a
    ld a, [hl+]
    ld [wTotSec], a
    inc hl                  ; skip the list name
    inc hl
    ld a, [hl+]
    ld e, a
    ld a, [hl+]
    ld d, a
    push hl
    call DrawPanelText
    pop hl
    inc hl                  ; skip the cover (loaded below)
    inc hl
    ld a, [hl+]
    ld [wVizL], a
    ld a, [hl+]
    ld [wVizM], a
    ld a, [hl+]
    ld [wVizH], a
    ld de, wStart
    ld b, 3
.start
    ld a, [hl+]
    ld [de], a
    inc de
    dec b
    jr nz, .start
    ld a, [hl+]
    ld [wTotalSecs], a
    ld a, [hl]
    ld [wTotalSecs + 1], a

    xor a
    ldh [hSecTick], a
    ldh [hPixel], a
    ldh [hEnded], a
    ldh [hHalf], a
    ldh [hVizFrameL], a
    ldh [hVizFrameH], a
    ld [wLastSec], a
    ld [wSecBCD], a
    ld [wMinBCD], a
    ld [wElapsed], a
    ld [wElapsed + 1], a
    dec a
    ld [wLastPixel], a
    ld [wLastVizL], a
    ld [wLastVizH], a
    ld a, [VolBPS]          ; 0 means 256
    ldh [hSub], a
    ld a, [VolVizK]
    ldh [hVizCnt], a
    call ClearViz
    ld a, STATE_PLAY
    ld [wState], a
    call DrawTime
    call UpdateProgress
    call DrawPlayingMarks
    call DrawStateIcon
    ld a, [wPlaying]
    call LoadCover
    call DrawArt
    jp StartTimer

StopSong:
    call HaltAudio
    xor a
    ldh [hEnded], a
    ld [wState], a
    call ClearViz
    ld a, [wView]
    and a
    call nz, DrawViz
    call DrawPlayingMarks
    jp DrawStateIcon

TogglePause:
    ld a, [wState]
    cp STATE_PLAY
    jr z, .pause
    cp STATE_PAUSE
    jr z, .resume
    jp PlayCursor           ; stopped: START plays the selected song
.pause
    call HaltAudio
    ld a, STATE_PAUSE
    ld [wState], a
    jp DrawStateIcon
.resume
    ld a, STATE_PLAY
    ld [wState], a
    call DrawStateIcon
    jp StartTimer

CheckEnded:
    ldh a, [hEnded]
    and a
    ret z
    xor a
    ldh [hEnded], a
    ld a, [wMode]
    and a
    jr z, .next             ; 0: loop all
    dec a
    jr z, .repeat           ; 1: repeat one
    dec a
    jr z, .shuffle          ; 2: shuffle
    jp StopSong             ; 3: play once
.next
    ld a, [wPlaying]
    inc a
    cp_num
    jr c, .go
    xor a
.go
    jp PlaySong
.repeat
    ld a, [wPlaying]
    jp PlaySong
.shuffle
    ldh a, [rDIV]
    ld b, a
    ld a, [wRand]
    add a, b
.mod
    ld hl, VolNumSongs
    sub [hl]
    jr nc, .mod
    add a, [hl]
    ld b, a
    ld a, [wPlaying]
    cp b
    ld a, b
    jr nz, .go
    jr .next

; ---- Time and progress -----------------------------------------------------------
UpdateTime:
    ld a, [wState]
    and a
    ret z
    ldh a, [hSecTick]
    ld b, a
    ld a, [wLastSec]
    cp b
    ret z
    inc a
    ld [wLastSec], a
    ld hl, wElapsed
    inc [hl]
    jr nz, .noCarry
    inc hl
    inc [hl]
.noCarry
    ld a, [wSecBCD]
    add a, 1
    daa
    cp $60
    jr c, .store
    ld a, [wMinBCD]
    add a, 1
    daa
    ld [wMinBCD], a
    xor a
.store
    ld [wSecBCD], a
    jp DrawTime

DrawTime:
    vaddr COL_INFO + 1, ROW_TIME
    ld a, [wMinBCD]
    call PrintBCD
    ld a, T_COLON
    call SafeWrite
    ld a, [wSecBCD]
    call PrintBCD
    ld a, T_SLASH
    call SafeWrite
    ld a, [wTotMin]
    call PrintBCD
    ld a, T_COLON
    call SafeWrite
    ld a, [wTotSec]
    jp PrintBCD

UpdateProgress:
    ldh a, [hPixel]
    ld b, a
    ld a, [wLastPixel]
    cp b
    ret z
    ld a, b
    ld [wLastPixel], a
    cp 97
    jr c, .ok
    ld b, 96
.ok
    ld a, b
    and 7
    ld c, a                 ; partial pixels
    srl b
    srl b
    srl b                   ; full tiles
    vaddr COL_INFO, ROW_BAR
    ld d, 12
.loop
    ld a, b
    and a
    jr z, .notFull
    dec b
    ld a, T_BAR0 + 8
    jr .put
.notFull
    ld a, c
    add a, T_BAR0
    ld c, 0
.put
    push bc
    call SafeWrite
    pop bc
    dec d
    jr nz, .loop
    ret

; ---- Album art and visualizer -------------------------------------------------
; a = song index: copy its 49 cover tiles into VRAM
LoadCover:
    call GetEntry
    ldh a, [hCGB]
    and a
    jp nz, LoadColorCover
    ld bc, 15
    add hl, bc
    ld a, [hl+]
    ld e, a
    ld d, [hl]
CopyCoverTiles:
    ld hl, $8000 + T_COVER * 16
    ld bc, 49 * 16
.loop
    ld a, [de]
    inc de
    push bc
    call SafeWrite
    pop bc
    dec bc
    ld a, b
    or c
    jr nz, .loop
    ret

DrawArt:
    call SetArtColors
    ld a, [wView]
    and a
    jp nz, DrawViz
    vaddr 0, ROW_ART
    ld c, T_COVER
.row
    ld d, 7
.col
    ld a, c
    inc c
    push bc
    call SafeWrite
    pop bc
    dec d
    jr nz, .col
    ld de, 32 - 7
    add hl, de
    ld a, c
    cp T_COVER + 49
    jr c, .row
    ret

ClearViz:
    ld hl, wVizRaw
    ld b, 8
    xor a
.loop
    ld [hl+], a
    dec b
    jr nz, .loop
    ret

; Fetch the current visualizer frame from ROM when it changes.
UpdateViz:
    ld a, [wView]
    and a
    ret z
    ld a, [wState]
    cp STATE_PLAY
    ret nz
    di
    ldh a, [hVizFrameL]
    ld c, a
    ldh a, [hVizFrameH]
    ld b, a
    ei
    ld a, [wLastVizL]
    cp c
    jr nz, .new
    ld a, [wLastVizH]
    cp b
    ret z
.new
    ld a, c
    ld [wLastVizL], a
    ld a, b
    ld [wLastVizH], a
    ; offset = viz start + frame * 8   (e:h:l, 24-bit)
    ld h, b
    ld l, c
    ld e, 0
REPT 3
    add hl, hl
    rl e
ENDR
    ld a, [wVizL]
    add a, l
    ld l, a
    ld a, [wVizM]
    adc a, h
    ld h, a
    ld a, [wVizH]
    adc a, e
    ld e, a
    ; bank = offset >> 14, address = $4000 | (offset & $3FFF)
    ld a, h
    rlca
    rlca
    and 3
    ld d, a
    ld a, e
    add a, a
    add a, a
    or d
    ld d, a                 ; bank, low 8 bits
    ld a, e
    rlca
    rlca
    and 1
    ld b, a                 ; bank, bit 8
    ld a, h
    and $3F
    or $40
    ld h, a
    ld c, d
    ld de, wVizRaw
    di                      ; borrow the ROM bank from the audio ISR
    ld a, c
    ld [$2000], a
    ld a, b
    ld [$3000], a
REPT 8
    ld a, [hl+]
    ld [de], a
    inc de
ENDR
    ldh a, [hBankLo]
    ld [$2000], a
    ldh a, [hBankHi]
    ld [$3000], a
    ei
    ; fall through

; Draw 14 bars (2 per tile) from wVizRaw.
DrawViz:
    ld hl, wVizRaw
    ld de, wHeights
    ld b, 7
.unpack
    ld a, [hl]
    swap a
    and $0F
    call .height
    ld a, [hl+]
    and $0F
    call .height
    dec b
    jr nz, .unpack

    vaddr 0, ROW_ART
    ld c, 48                ; pixels below the top tile row
.row
    ld de, wHeights
    ld a, 7
    ldh [hCount], a
.col
    ld a, [de]
    inc de
    call .fill
    ld b, a
    add a, a
    add a, a
    add a, a
    add a, b
    ld b, a                 ; left fill * 9
    ld a, [de]
    inc de
    call .fill
    add a, b
    add a, T_VIZ
    call SafeWrite
    ldh a, [hCount]
    dec a
    ldh [hCount], a
    jr nz, .col
    push de
    ld de, 32 - 7
    add hl, de
    pop de
    ld a, c
    sub 8
    ld c, a
    jr nc, .row
    ret

; a = height - c, clamped to 0..8
.fill
    sub c
    jr nc, .pos
    xor a
    ret
.pos
    cp 9
    ret c
    ld a, 8
    ret

; level a (0..15) -> pixel height stored at [de+]
.height
    push hl
    add a, LOW(HeightTable)
    ld l, a
    adc a, HIGH(HeightTable)
    sub l
    ld h, a
    ld a, [hl]
    ld [de], a
    inc de
    pop hl
    ret

HeightTable:
FOR I, 16
    db (I * 56 + 7) / 15
ENDR

; ---- Static screen ---------------------------------------------------------
DrawStatic:
    vaddr 0, 0
    ld de, HeaderMap
    ld b, 20
.header
    ld a, [de]
    inc de
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .header
    ; song list
    xor a
.list
    push af
    call GetEntry
    ld bc, 11
    add hl, bc
    ld a, [hl+]
    ld e, a
    ld d, [hl]
    pop af
    push af
    add a, ROW_LIST
    ld l, a
    ld h, 0
REPT 5
    add hl, hl
ENDR
    ld bc, $9800 + 2
    add hl, bc
    call PrintStr
    pop af
    inc a
    cp_num
    jr c, .list

    vaddr 0, ROW_ART - 1
    ld b, 20
.divider
    ld a, "-" - 32
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .divider

    ld de, NoSongStr
    call DrawPanelText
    call DrawHelp
    call DrawCursor
    call DrawMode
    call DrawTime
    call DrawStateIcon
    call DrawArt
    vaddr COL_INFO, ROW_BAR
    ld b, 12
.bar
    ld a, T_BAR0
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .bar
    ret

; de = 48 characters: 4 lines of 12 for the right-hand panel
DrawPanelText:
    vaddr COL_INFO, ROW_ART
    ld c, 4
.line
    ld b, 12
.char
    ld a, [de]
    inc de
    sub 32
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .char
    push de
    ld de, 32 - 12
    add hl, de
    pop de
    dec c
    jr nz, .line
    ret

CursorAddr:
    ld a, [wCursor]
    add a, ROW_LIST
    ld l, a
    ld h, 0
REPT 5
    add hl, hl
ENDR
    ld a, h
    add a, $98
    ld h, a
    ret

EraseCursor:
    call CursorAddr
    ld a, T_SPACE
    jp SafeWrite

DrawCursor:
    call CursorAddr
    ld a, T_CURSOR
    jp SafeWrite

; Note icon in column 1 next to the song that is playing / paused.
DrawPlayingMarks:
    vaddr 1, ROW_LIST
    ld c, 0
.loop
    ld a, [wState]
    and a
    jr z, .blank
    ld a, [wPlaying]
    cp c
    jr nz, .blank
    ld a, T_NOTE
    jr .put
.blank
    ld a, T_SPACE
.put
    push bc
    call SafeWrite
    pop bc
    ld de, 31
    add hl, de
    inc c
    ld a, c
    cp_num
    jr c, .loop

    ; Game Boy Color: the playing song's row uses the accent colours
    ldh a, [hCGB]
    and a
    ret z
    ld a, 1
    ldh [rVBK], a
    vaddr 1, ROW_LIST
    ld c, 0
.attrRow
    ld a, [wState]
    and a
    jr z, .plain
    ld a, [wPlaying]
    cp c
    ld a, 1
    jr z, .attr
.plain
    xor a
.attr
    ld d, a
    ld e, 19
.attrCol
    ld a, d
    call SafeWrite
    dec e
    jr nz, .attrCol
    ld a, l
    add a, 32 - 19
    ld l, a
    adc a, h
    sub l
    ld h, a
    inc c
    ld a, c
    cp_num
    jr c, .attrRow
    xor a
    ldh [rVBK], a
    ret

DrawStateIcon:
    vaddr COL_INFO, ROW_TIME
    ld a, [wState]
    and a
    ld a, T_STOP
    jr z, .put
    ld a, [wState]
    dec a
    ld a, T_PLAY
    jr z, .put
    ld a, T_PAUSE
.put
    jp SafeWrite

DrawMode:
    ld a, [wMode]
    ld l, a
    ld h, 0
    add hl, hl
    ld de, ModeNames
    add hl, de
    ld a, [hl+]
    ld e, a
    ld d, [hl]
    vaddr COL_INFO, ROW_MODE
    jp PrintStr

; ---- Game Boy Color ------------------------------------------------------------
; Palettes 0 (text) and 1 (accent), and the attribute map. LCD is off.
InitColors:
    ldh a, [hCGB]
    and a
    ret z
    ld a, $80
    ldh [rBCPS], a
    ld hl, UIPalettes
    ld b, UIPalettesEnd - UIPalettes
.pal
    ld a, [hl+]
    ldh [rBCPD], a
    dec b
    jr nz, .pal
    ld a, 1
    ldh [rVBK], a
    ld hl, $9800
    ld bc, $400
.clear
    xor a
    ld [hl+], a
    dec bc
    ld a, b
    or c
    jr nz, .clear
    ld a, 1
    ld hl, $9800            ; header
    ld b, 20
.hdr
    ld [hl+], a
    dec b
    jr nz, .hdr
    ld hl, $9800 + (ROW_ART - 1) * 32
    ld b, 20
.div
    ld [hl+], a
    dec b
    jr nz, .div
    ld hl, $9800 + ROW_BAR * 32 + COL_INFO
    ld b, 12
.bar
    ld [hl+], a
    dec b
    jr nz, .bar
    xor a
    ldh [rVBK], a
    ret

; hl = song entry. Copy its colour cover from ROM (banked, next to the audio)
; to wColor, 16 bytes at a time, then show the tiles and colours.
LoadColorCover:
    ld bc, 25
    add hl, bc
    ld a, [hl+]
    ld [wSrc], a
    ld a, [hl+]
    ld [wSrc + 1], a
    ld a, [hl]
    ld [wSrc + 2], a
    ld de, wColor
    ld a, COLOR_COVER_SIZE / 16
    ldh [hCount], a
.chunk
    push de
    ; bank = offset >> 14 (9 bits), address = $4000 | (offset & $3FFF)
    ld a, [wSrc + 1]
    ld h, a
    ld a, [wSrc + 2]
    ld e, a
    ld a, h
    rlca
    rlca
    and 3
    ld d, a
    ld a, e
    add a, a
    add a, a
    or d
    ld c, a
    ld a, e
    rlca
    rlca
    and 1
    ld b, a
    ld a, h
    and $3F
    or $40
    ld h, a
    ld a, [wSrc]
    ld l, a
    pop de
    di                      ; borrow the ROM bank from the audio ISR
    ld a, c
    ld [$2000], a
    ld a, b
    ld [$3000], a
REPT 16
    ld a, [hl+]
    ld [de], a
    inc de
ENDR
    ldh a, [hBankLo]
    ld [$2000], a
    ldh a, [hBankHi]
    ld [$3000], a
    ei
    ld a, [wSrc]
    add a, 16
    ld [wSrc], a
    ld a, [wSrc + 1]
    adc a, 0
    ld [wSrc + 1], a
    ld a, [wSrc + 2]
    adc a, 0
    ld [wSrc + 2], a
    ldh a, [hCount]
    dec a
    ldh [hCount], a
    jp nz, .chunk
    call SetArtColors
    ld de, wColor
    jp CopyCoverTiles

; Attributes and palettes 2..7 for the art area: the cover's own, or the
; visualizer's (red at the top, then orange, yellow, green).
SetArtColors:
    ldh a, [hCGB]
    and a
    ret z
    ld a, [wView]
    and a
    ld de, wColor + 49 * 16
    jr z, .attrs
    ld de, VizAttrs
.attrs
    ld a, 1
    ldh [rVBK], a
    vaddr 0, ROW_ART
    ld c, 49
.attr
    ld a, [de]
    inc de
    call SafeWrite
    ld a, l
    and 31
    cp 7
    jr nz, .same
    push de
    ld de, 32 - 7
    add hl, de
    pop de
.same
    dec c
    jr nz, .attr
    xor a
    ldh [rVBK], a
    ld a, [wView]
    and a
    ld de, wColor + 49 * 16 + 49
    jr z, .pals
    ld de, VizPalettes
.pals
    ld a, $80 | (2 * 8)     ; palette 2, colour 0, auto-increment
    ldh [rBCPS], a
    ld c, 6 * 8
.palByte
    ld a, [de]
    inc de
    ld b, a
.wait
    ldh a, [rSTAT]          ; palette RAM is locked while the screen is drawn
    and 2
    jr nz, .wait
    di
    ldh a, [rSTAT]
    and 2
    jr z, .write
    ei
    jr .wait
.write
    ld a, b
    ldh [rBCPD], a
    ei
    dec c
    jr nz, .palByte
    ret

MACRO rgb ; r, g, b (0..31)
    dw (\1) | (\2) << 5 | (\3) << 10
ENDM
UIPalettes:
    rgb 31, 31, 27          ; 0: text
    rgb 23, 24, 22
    rgb 12, 13, 17
    rgb 2, 3, 7
    rgb 31, 31, 27          ; 1: accent (header, divider, progress, playing song)
    rgb 22, 24, 30
    rgb 13, 16, 27
    rgb 4, 7, 24
UIPalettesEnd:
VizPalettes:
    rgb 31, 31, 27          ; red
    rgb 31, 31, 27
    rgb 31, 31, 27
    rgb 30, 5, 4
    rgb 31, 31, 27          ; orange
    rgb 31, 31, 27
    rgb 31, 31, 27
    rgb 31, 15, 2
    rgb 31, 31, 27          ; yellow
    rgb 31, 31, 27
    rgb 31, 31, 27
    rgb 27, 25, 2
    rgb 31, 31, 27          ; green
    rgb 31, 31, 27
    rgb 31, 31, 27
    rgb 5, 22, 6
    ds 16, 0
VizAttrs:
    ds 7, 2
    ds 7, 3
    ds 7, 4
    ds 28, 5

; ---- Helpers -----------------------------------------------------------------
; hl = SongTable + a * 32
GetEntry:
    ld l, a
    ld h, 0
REPT 5
    add hl, hl
ENDR
    ld de, SongTable
    add hl, de
    ret

; Write tile a to [hl+], waiting until VRAM is accessible. Clobbers b.
SafeWrite:
    ld b, a
.wait
    ldh a, [rSTAT]
    and 2
    jr nz, .wait
    di                      ; don't let the ISR sneak in between check & write
    ldh a, [rSTAT]
    and 2
    jr z, .write
    ei
    jr .wait
.write
    ld [hl], b
    ei
    inc hl
    ret

; Print zero-terminated ASCII string de at hl.
PrintStr:
    ld a, [de]
    and a
    ret z
    sub 32
    call SafeWrite
    inc de
    jr PrintStr

; Print BCD byte a as two digits.
PrintBCD:
    push af
    swap a
    and $0F
    add a, T_ZERO
    call SafeWrite
    pop af
    and $0F
    add a, T_ZERO
    jp SafeWrite

MemCopy:
    ld a, [de]
    ld [hl+], a
    inc de
    dec bc
    ld a, b
    or c
    jr nz, MemCopy
    ret

; ---- Strings --------------------------------------------------------------------
NoSongStr:  db "PICK A SONG!"
            ds 36, " "
HelpStr:    db "A:PLAY B:STOP <>:VIZ", 0
HelpVizStr: db "<>:SKIP 5S  B:BACK  ", 0
ModeNames:  dw ModeAll, ModeOne, ModeShuf, ModeOnce
ModeAll:    db "SEL:LOOP ALL", 0
ModeOne:    db "SEL:REPEAT 1", 0
ModeShuf:   db "SEL:SHUFFLE ", 0
ModeOnce:   db "SEL:ONCE    ", 0
