; =====================================================================
;  GAME BOY JUKEBOX
;  Streams 4-bit PCM at 8192 Hz using "master volume" playback:
;  channel 3 outputs a constant level, and a timer interrupt writes a new
;  value to NR50 (master volume, left and right separately) for every
;  sample. That works the same on every Game Boy model and emulator.
;  Each data nibble is mapped to an NR50 value through a lookup table
;  (tools/convert.py), which also implements the volume setting.
;  Songs live in ROM banks 1..N of an MBC5 cartridge (up to 8 MiB).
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
DEF rNR31  EQU $FF1B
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

DEF IEF_VBLANK EQU %001
DEF IEF_TIMER  EQU %100

DEF WAVE_FREQ  EQU 1792  ; any value works: the wave is constant
DEF TIMER_TMA  EQU 256 - 32 ; 262144 Hz / 32 = 8192 Hz

; Joypad bits (wJoyHeld / wJoyNew)
DEF PAD_A      EQU 0
DEF PAD_B      EQU 1
DEF PAD_SELECT EQU 2
DEF PAD_START  EQU 3
DEF PAD_RIGHT  EQU 4
DEF PAD_LEFT   EQU 5
DEF PAD_UP     EQU 6
DEF PAD_DOWN   EQU 7

; Tile numbers (ASCII 32..95 map to tiles 0..63)
DEF T_SPACE  EQU 0
DEF T_ZERO   EQU "0" - 32
DEF T_COLON  EQU ":" - 32
DEF T_SLASH  EQU "/" - 32
DEF T_NOTE   EQU 64
DEF T_PLAY   EQU 65
DEF T_PAUSE  EQU 66
DEF T_STOP   EQU 67
DEF T_SPKR   EQU 68
DEF T_CURSOR EQU 69
DEF T_FILL   EQU 70
DEF T_BAR0   EQU 71          ; 71..79 = bar with 0..8 columns filled
DEF T_INV    EQU 128         ; inverted copy of the font

DEF STATE_STOP  EQU 0
DEF STATE_PLAY  EQU 1
DEF STATE_PAUSE EQU 2

DEF NUM_MODES EQU 4

; Screen layout (rows)
DEF ROW_LIST     EQU 2
DEF ROW_TITLE    EQU 10
DEF ROW_ARTIST   EQU 11
DEF ROW_PROGRESS EQU 13
DEF ROW_TIME     EQU 14
DEF ROW_VOLUME   EQU 15

MACRO vaddr ; x, y
    ld hl, $9800 + (\2) * 32 + (\1)
ENDM

INCLUDE "build/songs.inc"
INCLUDE "build/font.inc"
INCLUDE "build/lut.inc"
INCLUDE "build/banks.asm"

; ---- Variables ------------------------------------------------------
SECTION "HRAM vars", HRAM
hPtrLo:    ds 1
hPtrHi:    ds 1
hBankLo:   ds 1
hBankHi:   ds 1
hRemL:     ds 1   ; blocks left to play (24-bit)
hRemM:     ds 1
hRemH:     ds 1
hSub:      ds 1   ; blocks within the current second (256 per second)
hSecTick:  ds 1   ; incremented once per second of playback
hPixCntL:  ds 1   ; blocks until the progress bar grows a pixel
hPixCntH:  ds 1
hPixRelL:  ds 1
hPixRelH:  ds 1
hPixel:    ds 1   ; progress in pixels (0..144)
hEnded:    ds 1   ; set by the ISR when the song finishes
hVBlank:   ds 1
hHalf:     ds 1   ; 1 = high nibble was just played
hLutPage:  ds 1   ; HIGH() of the lookup page for the current volume

SECTION "WRAM vars", WRAM0
wJoyHeld:   ds 1
wJoyNew:    ds 1
wCursor:    ds 1
wPlaying:   ds 1
wState:     ds 1
wVolume:    ds 1
wMode:      ds 1
wLastSec:   ds 1
wSecBCD:    ds 1
wMinBCD:    ds 1
wTotMin:    ds 1
wTotSec:    ds 1
wLastPixel: ds 1
wRand:      ds 1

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

; ---- Audio streaming interrupt -----------------------------------------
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
    ldh a, [hLutPage]       ; page: byte -> NR50 for the high nibble
    ld h, a
    ld a, [hl]
.outHigh
    ldh [rNR50], a
    pop hl
    pop af
    reti

.lowNibble
    ldh a, [hLutPage]
    inc a                   ; next page: byte -> NR50 for the low nibble
    ld h, a
    ld a, [hl]
.outLow
    ldh [rNR50], a
    ; advance to the next byte
    ldh a, [hPtrLo]
    inc a
    ldh [hPtrLo], a
    and $0F
    jr nz, .done            ; still inside the 16-byte block
    ; ---- end of a block (1/256 s) ----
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
    ; count down the blocks remaining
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
    inc a
    ldh [hSub], a
    jr nz, .noSecond
    ldh a, [hSecTick]
    inc a
    ldh [hSecTick], a
.noSecond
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
    ld hl, $8800
    ld de, InvTiles
    ld bc, InvTilesEnd - InvTiles
    call MemCopy
    ; clear the tile map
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
    xor a
    ld hl, wJoyHeld
    ld b, wRand - wJoyHeld + 1
.clrVars
    ld [hl+], a
    dec b
    jr nz, .clrVars
    ld c, LOW(hPtrLo)
    ld b, hVBlank - hPtrLo + 1
.clrHram
    ldh [c], a
    inc c
    dec b
    jr nz, .clrHram
    ld a, HIGH(Nr50Lut)
    ldh [hLutPage], a
    ld a, $FF
    ld [wLastPixel], a
    ld a, 1
    ld [$2000], a
    xor a
    ld [$3000], a

    call DrawStatic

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
    call nz, StopSong
    ld a, [wJoyNew]
    bit PAD_START, a
    call nz, TogglePause
    ld a, [wJoyNew]
    bit PAD_RIGHT, a
    call nz, VolumeUp
    ld a, [wJoyNew]
    bit PAD_LEFT, a
    call nz, VolumeDown
    ld a, [wJoyNew]
    bit PAD_SELECT, a
    call nz, NextMode
    ret

CursorUp:
    call EraseCursor
    ld a, [wCursor]
    and a
    jr nz, .dec
    ld a, NUM_SONGS
.dec
    dec a
    ld [wCursor], a
    jp DrawCursor

CursorDown:
    call EraseCursor
    ld a, [wCursor]
    inc a
    cp NUM_SONGS
    jr c, .ok
    xor a
.ok
    ld [wCursor], a
    jp DrawCursor

PlayCursor:
    ld a, [wCursor]
    jp PlaySong

; wVolume: 0 = loudest .. NUM_VOLUMES-1 = quietest
VolumeUp:
    ld a, [wVolume]
    and a
    ret z
    dec a
    jr SetVolume
VolumeDown:
    ld a, [wVolume]
    cp NUM_VOLUMES - 1
    ret z
    inc a
SetVolume:
    ld [wVolume], a
    add a, a                ; two pages per volume
    add a, HIGH(Nr50Lut)
    ldh [hLutPage], a
    jp DrawVolume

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
; Disable the streaming timer and silence channel 3.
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
    ld a, TIMER_TMA
    ldh [rTMA], a
    ldh [rTIMA], a
    ldh a, [rIF]
    and ~IEF_TIMER
    ldh [rIF], a
    ldh a, [rIE]
    or IEF_TIMER
    ldh [rIE], a
    ld a, %101              ; enabled, 262144 Hz -> 8192 Hz with TMA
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
    ld a, [hl+]
    ldh [hRemM], a
    ld a, [hl+]
    ldh [hRemH], a
    ld a, [hl+]
    ldh [hPixRelL], a
    ldh [hPixCntL], a
    ld a, [hl+]
    ldh [hPixRelH], a
    ldh [hPixCntH], a
    ld a, [hl+]
    ld [wTotMin], a
    ld a, [hl+]
    ld [wTotSec], a
    inc hl                  ; skip short name
    inc hl
    ld a, [hl+]
    ld e, a
    ld a, [hl+]
    ld d, a
    push hl
    vaddr 0, ROW_TITLE
    call ClearRow
    vaddr 0, ROW_TITLE
    call PrintStr
    pop hl
    ld a, [hl+]
    ld e, a
    ld d, [hl]
    vaddr 0, ROW_ARTIST
    call ClearRow
    vaddr 0, ROW_ARTIST
    call PrintStr

    xor a
    ldh [hSub], a
    ldh [hSecTick], a
    ldh [hPixel], a
    ldh [hEnded], a
    ldh [hHalf], a
    ld [wLastSec], a
    ld [wSecBCD], a
    ld [wMinBCD], a
    dec a
    ld [wLastPixel], a
    ld a, STATE_PLAY
    ld [wState], a
    call DrawTime
    call UpdateProgress
    call DrawPlayingMarks
    call DrawStateIcon
    jp StartTimer

StopSong:
    call HaltAudio
    xor a
    ldh [hEnded], a
    ld [wState], a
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
    cp NUM_SONGS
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
    sub NUM_SONGS
    jr nc, .mod
    add a, NUM_SONGS
    ld b, a
    ld a, [wPlaying]
    cp b
    ld a, b
    jr nz, .go
    jr .next

; ---- Display updates -----------------------------------------------------------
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
    vaddr 3, ROW_TIME
    ld a, [wMinBCD]
    call PrintBCD
    ld a, T_COLON
    call SafeWrite
    ld a, [wSecBCD]
    call PrintBCD
    ld a, T_SPACE
    call SafeWrite
    ld a, T_SLASH
    call SafeWrite
    ld a, T_SPACE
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
    cp 145
    jr c, .ok
    ld b, 144
.ok
    ld a, b
    and 7
    ld c, a                 ; partial pixels
    srl b
    srl b
    srl b                   ; full tiles
    vaddr 1, ROW_PROGRESS
    ld d, 18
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

DrawStatic:
    vaddr 0, 0
    ld de, HeaderStr
    call PrintInv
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
    ; hl = $9800 + (ROW_LIST + a) * 32 + 2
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
    cp NUM_SONGS
    jr c, .list

    vaddr 0, ROW_LIST + NUM_SONGS + 1 - 1
    ld b, 20
.divider
    ld a, "-" - 32
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .divider

    vaddr 0, ROW_TITLE
    ld de, NoSongStr
    call PrintStr
    vaddr 0, 16
    ld de, Help1Str
    call PrintStr
    vaddr 0, 17
    ld de, Help2Str
    call PrintStr
    vaddr 0, ROW_VOLUME
    ld a, T_SPKR
    call SafeWrite
    call DrawCursor
    call DrawVolume
    call DrawMode
    call DrawTime
    call DrawStateIcon
    ; empty progress bar
    vaddr 1, ROW_PROGRESS
    ld b, 18
.bar
    ld a, T_BAR0
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .bar
    ret

; hl -> VRAM address of the cursor column for the current row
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
    cp NUM_SONGS
    jr c, .loop
    ret

DrawStateIcon:
    vaddr 1, ROW_TIME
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

DrawVolume:
    vaddr 1, ROW_VOLUME
    ld a, [wVolume]
    cpl
    add a, NUM_VOLUMES + 1  ; bars = NUM_VOLUMES - wVolume
    ld c, a
    ld b, NUM_VOLUMES
.loop
    ld a, c
    and a
    ld a, T_BAR0
    jr z, .put
    dec c
    ld a, T_BAR0 + 8
.put
    push bc
    call SafeWrite
    pop bc
    dec b
    jr nz, .loop
    ret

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
    vaddr 10, ROW_VOLUME
    jp PrintStr

; ---- Helpers -----------------------------------------------------------------
; hl = SongTable + a * SONG_ENTRY_SIZE
GetEntry:
    ld l, a
    ld h, 0
    ld d, h
    ld e, l
REPT 4
    add hl, hl
ENDR
    add hl, de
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

PrintInv:
    ld a, [de]
    and a
    ret z
    add a, T_INV - 32
    call SafeWrite
    inc de
    jr PrintInv

ClearRow:
    ld c, 20
.loop
    xor a
    call SafeWrite
    dec c
    jr nz, .loop
    ret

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
HeaderStr:  db "  GAME BOY JUKEBOX  ", 0
NoSongStr:  db "PICK A SONG!", 0
Help1Str:   db "A:PLAY B:STOP <>:VOL", 0
Help2Str:   db "START:PAUSE SEL:MODE", 0
ModeNames:  dw ModeAll, ModeOne, ModeShuf, ModeOnce
ModeAll:    db "LOOP ALL  ", 0
ModeOne:    db "REPEAT ONE", 0
ModeShuf:   db "SHUFFLE   ", 0
ModeOnce:   db "PLAY ONCE ", 0
