/* =====================================================================
   GAME BOY ADVANCE JUKEBOX
   Audio: 4-bit IMA ADPCM in ROM, decoded to 8-bit samples (with
   noise-shaped rounding) into a ring buffer. Timer 0 sets the sample
   rate; timer 1 counts 16 samples and its interrupt feeds 16 bytes to
   Direct Sound FIFO A, so the stream is exact with no DMA tricks.
   Video: mode 3 (15-bit bitmap). Colors are themed on each album cover.
   Data (songs, covers, visualizer levels, text) comes from
   tools/gba_convert.py as assets.bin.
   ===================================================================== */
#include "gba_font.h"

typedef unsigned char u8;
typedef signed char s8;
typedef unsigned short u16;
typedef short s16;
typedef unsigned int u32;
typedef int s32;

#define REG16(a) (*(volatile u16 *)(a))
#define REG32(a) (*(volatile u32 *)(a))
#define VRAM ((volatile u16 *)0x06000000)
#define IWRAM_CODE __attribute__((section(".iwram.text"), target("arm"), noinline))
#define RGB(r, g, b) ((r) | ((g) << 5) | ((b) << 10))

#define REG_DISPCNT   0x04000000
#define REG_DISPSTAT  0x04000004
#define REG_SOUNDCNT_L 0x04000080
#define REG_SOUNDCNT_H 0x04000082
#define REG_SOUNDCNT_X 0x04000084
#define REG_FIFO_A    0x040000A0
#define REG_DMA3SAD   0x040000D4
#define REG_DMA3DAD   0x040000D8
#define REG_DMA3CNT   0x040000DC
#define REG_TM0CNT_L  0x04000100
#define REG_TM0CNT_H  0x04000102
#define REG_TM1CNT_L  0x04000104
#define REG_TM1CNT_H  0x04000106
#define REG_KEYINPUT  0x04000130
#define REG_IE        0x04000200
#define REG_IF        0x04000202
#define REG_WAITCNT   0x04000204
#define REG_IME       0x04000208
#define BIOS_IF       0x03007FF8
#define ISR_VECTOR    0x03007FFC

#define IRQ_VBLANK 1
#define IRQ_TIMER1 (1 << 4)

enum { K_A = 1, K_B = 2, K_SELECT = 4, K_START = 8, K_RIGHT = 16, K_LEFT = 32,
       K_UP = 64, K_DOWN = 128, K_R = 256, K_L = 512 };

/* ---- Data from tools/gba_convert.py (layout must match) ---------------- */
#define MAX_SONGS 24
#define ROWS 7
typedef struct {
    u32 audio_off, nblocks, viz_off, nviz, cover_off, nsamples;
    u16 accent, pad;
    char name[20], title[40], artist[40];
} Song;
typedef struct {
    char magic[4];
    u32 nsongs, rate, reload;
    char title[16];
    Song songs[MAX_SONGS];
} Volume;
extern const u8 assets[];
#define VOL ((const Volume *)assets)
#define BLOCK 512                 /* samples per ADPCM block */
#define BLOCK_BYTES (4 + BLOCK / 2)
#define VIZ_SAMPLES 1024          /* samples per visualizer frame */
#define BANDS 28
#define SKIP_SECS 5

/* ---- Audio --------------------------------------------------------------- */
#define RING 8192
static s8 ring[RING] __attribute__((aligned(4)));
static volatile u32 rd, wr;       /* free-running ring positions */
static volatile u32 played;       /* samples of the current song played */
static volatile u8 audio_on;
static const u8 *dec_ptr;
static u32 dec_block, dec_end;
static s32 nsh_err;

IWRAM_CODE void isr(void) {
    u16 f = REG16(REG_IE) & REG16(REG_IF);
    if (f & IRQ_TIMER1) {
        if (audio_on && wr - rd >= 16) {
            const u32 *s = (const u32 *)&ring[rd & (RING - 1)];
            REG32(REG_FIFO_A) = s[0];
            REG32(REG_FIFO_A) = s[1];
            REG32(REG_FIFO_A) = s[2];
            REG32(REG_FIFO_A) = s[3];
            rd += 16;
            played += 16;
        } else {
            REG32(REG_FIFO_A) = 0;
            REG32(REG_FIFO_A) = 0;
            REG32(REG_FIFO_A) = 0;
            REG32(REG_FIFO_A) = 0;
        }
    }
    REG16(REG_IF) = f;
    REG16(BIOS_IF) |= f;
}

static const s16 steps[89] = {7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,
 80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,
 963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,
 6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767};
static const s8 idxadj[16] = {-1,-1,-1,-1,2,4,6,8,-1,-1,-1,-1,2,4,6,8};

IWRAM_CODE void decode_block(const u8 *src, s8 *dst) {
    s32 pred = (s16)(src[0] | src[1] << 8), index = src[2], err = nsh_err;
    src += 4;
    for (int i = 0; i < BLOCK; ++i) {
        u32 code = (i & 1) ? src[i >> 1] >> 4 : src[i >> 1] & 15;
        s32 step = steps[index], diff = step >> 3;
        if (code & 1) diff += step >> 2;
        if (code & 2) diff += step >> 1;
        if (code & 4) diff += step;
        pred = (code & 8) ? pred - diff : pred + diff;
        if (pred > 32767) pred = 32767;
        if (pred < -32768) pred = -32768;
        index += idxadj[code];
        if (index < 0) index = 0;
        if (index > 88) index = 88;
        /* 16 -> 8 bits, first-order noise shaping */
        s32 v = pred + err, o = (v + 128) >> 8;
        if (o > 127) o = 127;
        if (o < -128) o = -128;
        err = v - (o << 8);
        if (err > 255) err = 255;
        if (err < -256) err = -256;
        dst[i] = (s8)o;
    }
    nsh_err = err;
}

static void pump(void) {
    while (dec_block < dec_end && RING - (wr - rd) >= BLOCK) {
        decode_block(dec_ptr + dec_block * BLOCK_BYTES, &ring[wr & (RING - 1)]);
        wr += BLOCK;
        dec_block++;
    }
}

/* Start decoding at `block`; the ring is emptied first. */
static void audio_at(u32 block) {
    REG16(REG_IME) = 0;
    rd = wr = 0;
    played = block * BLOCK;
    REG16(REG_IME) = 1;
    dec_block = block;
    nsh_err = 0;
    pump();
}

/* ---- Helpers ------------------------------------------------------------ */
void *memset(void *d, int c, unsigned n) { u8 *p = d; while (n--) *p++ = c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { u8 *p = d; const u8 *q = s; while (n--) *p++ = *q++; return d; }

static inline void vblank_wait(void) { __asm__ volatile("swi 0x05" ::: "r0", "r1", "r2", "r3", "memory"); }

static u32 rng = 0x2545F491;
static u32 rnd(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }

/* ---- Skin: an early-2000s desktop media player ----------------------------
   Brushed-metal panels with bevels, a blue title bar, a green-on-black LCD
   with a scrolling title, a black playlist, a classic green-yellow-red
   spectrum analyzer, and transport buttons that press in with L/A/START/B/R. */
#define C_LIGHT  RGB(26, 27, 29)
#define C_MID    RGB(18, 19, 22)
#define C_DARK   RGB(4, 4, 6)
#define C_LCD    RGB(0, 1, 1)
#define C_GREEN  RGB(0, 29, 5)
#define C_GDIM   RGB(0, 13, 4)
#define C_WHITE  RGB(31, 31, 31)
#define C_SEL    RGB(2, 5, 21)
#define C_PEAK   RGB(22, 22, 24)
#define C_TITLE  RGB(31, 31, 31)

static u16 bgcol[160], vizcol[112];
static volatile u32 dma_fill;

static u16 mix(u16 a, u16 b, int t) { /* t/256 of b */
    int r = (a & 31) + (((b & 31) - (a & 31)) * t >> 8);
    int g = (a >> 5 & 31) + (((b >> 5 & 31) - (a >> 5 & 31)) * t >> 8);
    int bl = (a >> 10 & 31) + (((b >> 10 & 31) - (a >> 10 & 31)) * t >> 8);
    return RGB(r, g, bl);
}

static void hfill(int x, int y, int w, u16 c) {
    if (w <= 0) return;
    dma_fill = c | (u32)c << 16;
    REG32(REG_DMA3SAD) = (u32)&dma_fill;
    REG32(REG_DMA3DAD) = (u32)&VRAM[y * 240 + x];
    REG32(REG_DMA3CNT) = w | (0x8100u << 16);
}
static void fill(int x, int y, int w, int h, u16 c) { for (int j = 0; j < h; ++j) hfill(x, y + j, w, c); }
static void fill_bg(int x, int y, int w, int h) { for (int j = 0; j < h; ++j) hfill(x, y + j, w, bgcol[y + j]); }

/* 3D edge: raised = light top/left, dark bottom/right; sunken = the reverse */
static void bevel(int x, int y, int w, int h, int raised) {
    u16 tl = raised ? C_LIGHT : C_DARK, br = raised ? C_DARK : C_LIGHT;
    hfill(x, y, w, tl);
    fill(x, y, 1, h, tl);
    hfill(x, y + h - 1, w, br);
    fill(x + w - 1, y, 1, h, br);
}
static void panel(int x, int y, int w, int h, u16 inside) { bevel(x, y, w, h, 0); fill(x + 1, y + 1, w - 2, h - 2, inside); }

static void glyph(int x, int y, int ch, u16 c, int s) {
    if (ch < 32 || ch > 95) ch = 32;
    const u8 *rows = font5x7[ch - 32];
    for (int r = 0; r < 7; ++r)
        for (int k = 0; k < 5; ++k)
            if (rows[r] & (16 >> k)) {
                if (s == 1) VRAM[(y + r) * 240 + x + k] = c;
                else fill(x + k * s, y + r * s, s, s, c);
            }
}
static void glyph_clip(int x, int y, int ch, u16 c, int x0, int x1) {
    if (ch < 32 || ch > 95) ch = 32;
    const u8 *rows = font5x7[ch - 32];
    for (int r = 0; r < 7; ++r)
        for (int k = 0; k < 5; ++k)
            if ((rows[r] & (16 >> k)) && x + k >= x0 && x + k < x1) VRAM[(y + r) * 240 + x + k] = c;
}
static int text(int x, int y, const char *str, int max, u16 c, int s) {
    while (*str && max-- > 0) { glyph(x, y, *str++, c, s); x += 6 * s; }
    return x;
}
static int slen(const char *s) { int n = 0; while (s[n]) ++n; return n; }
static char *fmt_time(char *p, u32 secs) {
    u32 m = secs / 60, s = secs % 60;
    if (m > 99) m = 99;
    *p++ = '0' + m / 10;
    *p++ = '0' + m % 10;
    *p++ = ':';
    *p++ = '0' + s / 10;
    *p++ = '0' + s % 10;
    *p = 0;
    return p;
}
static char *fmt_num(char *p, u32 v) {
    char t[10]; int n = 0;
    do t[n++] = '0' + v % 10; while (v /= 10);
    while (n) *p++ = t[--n];
    *p = 0;
    return p;
}
static char *cat(char *p, const char *s) { while (*s) *p++ = *s++; *p = 0; return p; }

/* 9x5 icons for the transport buttons */
static const char *const icons[5][5] = {
    { "...#...#.", "..##..##.", ".###.###.", "..##..##.", "...#...#." },   /* previous */
    { "...#.....", "...##....", "...###...", "...##....", "...#....." },   /* play */
    { "..##.##..", "..##.##..", "..##.##..", "..##.##..", "..##.##.." },   /* pause */
    { "..#####..", "..#####..", "..#####..", "..#####..", "..#####.." },   /* stop */
    { ".#...#...", ".##..##..", ".###.###.", ".##..##..", ".#...#..." },   /* next */
};
static const char *const btn_labels[5] = { "L", "A", "START", "B", "R" };
static const u32 btn_keys[5] = { K_L, K_A, K_START, K_B, K_R };

/* ---- Player state ----------------------------------------------------------- */
enum { STOP, PLAY, PAUSE };
enum { M_ALL, M_ONE, M_SHUFFLE, M_ONCE, NUM_MODES };
static const char *const mode_names[NUM_MODES] = { "LOOP ALL", "REPEAT 1", "SHUFFLE", "ONCE" };
static int state, cur, cursor, view, mode, top, lcd_song = -1, art_song = -1;
static u32 keys, keys_new, frame, btn_state = ~0u;
static int hold_ud, hold_lr;
static char toast[40];
static int toast_timer;
static char marquee[140];
static int marquee_len, marquee_x;
static int bar_h[BANDS], peak_h[BANDS], peak_t[BANDS];
static int last_sec = -1, last_px = -1;

/* layout */
#define LCD_X 3
#define LCD_Y 14
#define LIST_Y 57
#define ART_X 126
#define ART_Y 14
#define VIZ_BOTTOM (ART_Y + 109)
#define SEEK_Y 130
#define BTN_Y 139
#define ROW_Y(i) (LIST_Y + ((i) - top) * 10)
#define VISIBLE(i) ((i) >= top && (i) < top + ROWS)

static int shown(void) { return state == STOP ? cursor : cur; }
static const Song *song(int i) { return &VOL->songs[i]; }
static u32 elapsed_secs(void) { return state == STOP ? 0 : played / VOL->rate; }

static const u8 btn_x[5] = { 4, 30, 56, 96, 122 }, btn_w[5] = { 23, 23, 37, 23, 23 };
static void draw_button(int k, int down) {
    int x = btn_x[k], w = btn_w[k], h = 18, d = down ? 1 : 0;
    fill(x + 1, BTN_Y + 1, w - 2, h - 2, down ? mix(C_MID, C_DARK, 60) : C_MID);
    bevel(x, BTN_Y, w, h, !down);
    int ix = x + (w - 9) / 2;
    for (int r = 0; r < 5; ++r)
        for (int c = 0; c < 9; ++c)
            if (icons[k][r][c] == '#') VRAM[(BTN_Y + 3 + r + d) * 240 + ix + c + d] = down ? C_GREEN : C_WHITE;
    int n = slen(btn_labels[k]);
    text(x + (w - n * 6) / 2 + 1 + d, BTN_Y + 9 + d, btn_labels[k], n, down ? C_GREEN : C_LIGHT, 1);
}

static void update_buttons(void) {
    for (int k = 0; k < 5; ++k) {
        u32 down = (keys & btn_keys[k]) != 0;
        if (((btn_state >> k) & 1) != down) {
            draw_button(k, down);
            btn_state = (btn_state & ~(1u << k)) | (down << k);
        }
    }
}

static void draw_hints(void) {
    fill_bg(156, 140, 82, 17);
    text(158, 141, view ? "<> SKIP 5S" : "<> VISUALS", 10, C_LIGHT, 1);
    text(158, 150, view ? "B  BACK" : "SEL MODE", 10, C_LIGHT, 1);
}

static void draw_skin(void) {
    for (int y = 0; y < 160; ++y) bgcol[y] = mix(RGB(20, 21, 24), RGB(12, 13, 16), y * 256 / 160);
    for (int y = 0; y < 112; ++y) {                /* spectrum: green, yellow, red at the top */
        int h = 111 - y, t = h * 256 / 104;
        vizcol[y] = t < 128 ? mix(RGB(0, 24, 2), RGB(26, 30, 0), t * 2) : mix(RGB(26, 30, 0), RGB(31, 5, 0), (t - 128) * 2 > 255 ? 255 : (t - 128) * 2);
    }
    fill_bg(0, 0, 240, 160);
    /* title bar */
    for (int y = 0; y < 12; ++y) hfill(0, y, 240, mix(RGB(4, 10, 25), RGB(12, 20, 31), y < 6 ? y * 40 : (11 - y) * 40));
    char buf[40], *p = cat(buf, "JUKEBOX ADVANCE");
    if (VOL->title[0]) cat(cat(p, " - "), VOL->title);   /* the ROM maker allows no name */
    text(4, 3, buf, 34, C_TITLE, 1);
    for (int k = 0; k < 3; ++k) {                  /* decorative window buttons */
        int x = 211 + k * 9;
        fill(x + 1, 3, 6, 6, C_MID);
        bevel(x, 2, 8, 8, 1);
    }
    hfill(213, 7, 3, C_DARK);
    bevel(222, 4, 5, 4, 0);
    for (int i = 0; i < 4; ++i) { VRAM[(4 + i) * 240 + 231 + i] = C_DARK; VRAM[(4 + i) * 240 + 234 - i] = C_DARK; }
    /* frames */
    panel(LCD_X, LCD_Y, 118, 40, C_LCD);
    panel(LCD_X, LIST_Y - 1, 118, 72, 0);
    panel(ART_X - 1, ART_Y - 1, 114, 114, 0);
    panel(4, SEEK_Y, 232, 5, C_DARK);
    for (int k = 0; k < 5; ++k) draw_button(k, 0);
    btn_state = 0;
    draw_hints();
}

/* ---- LCD ---------------------------------------------------------------------- */
static void lcd_icon(void) {
    fill(7, 18, 7, 7, C_LCD);
    for (int r = 0; r < 7; ++r)
        for (int c = 0; c < 7; ++c) {
            int on = state == PLAY ? (c <= r && c <= 6 - r) && c < 6
                   : state == PAUSE ? (c == 1 || c == 2 || c == 4 || c == 5)
                   : (r >= 1 && r <= 5 && c >= 1 && c <= 5);
            if (on) VRAM[(18 + r) * 240 + 7 + c] = C_GREEN;
        }
}

static void lcd_time(void) {
    char buf[8];
    u32 total = song(shown())->nsamples / VOL->rate, e = elapsed_secs();
    if (e > total) e = total;
    fill(17, 16, 62, 15, C_LCD);
    fmt_time(buf, e);
    text(18, 17, buf, 5, C_GREEN, 2);
}

static void set_marquee(void) {
    const Song *s = song(shown());
    char *p = marquee;
    p = cat(p, s->title);
    p = cat(p, " - ");
    p = cat(p, s->artist);
    marquee_len = p - marquee;
    if (marquee_len > 18) cat(p, "  ***  ");
    marquee_x = 0;
}

static void lcd_marquee(void) {
    fill(5, 35, 114, 8, C_LCD);
    if (toast_timer > 0) {
        int n = slen(toast);
        text(5 + (114 - n * 6) / 2, 35, toast, 19, C_WHITE, 1);
        return;
    }
    if (marquee_len <= 18) { text(6, 35, marquee, 18, C_GREEN, 1); return; }
    int total = slen(marquee), w = total * 6, off = marquee_x % w;
    int first = off / 6, x = 6 - off % 6;
    for (int i = 0; x < 119; ++i, x += 6)
        glyph_clip(x, 35, marquee[(first + i) % total], C_GREEN, 6, 118);
}

static void lcd_info(void) {
    char buf[24], *p = buf;
    fill(5, 44, 114, 8, C_LCD);
    if (shown() < 9) *p++ = '0';
    p = fmt_num(p, shown() + 1);
    *p++ = '/';
    if (VOL->nsongs < 10) *p++ = '0';
    fmt_num(p, VOL->nsongs);
    text(6, 44, buf, 5, C_GDIM, 1);
    text(118 - slen(mode_names[mode]) * 6, 44, mode_names[mode], 8, C_GDIM, 1);
}

static void draw_lcd(void) {
    char buf[12], *p;
    fill(LCD_X + 1, LCD_Y + 1, 116, 38, C_LCD);
    lcd_icon();
    last_sec = -1;
    fill(84, 17, 34, 16, C_LCD);
    fmt_time(buf, song(shown())->nsamples / VOL->rate);
    text(86, 17, buf, 5, C_GDIM, 1);
    p = fmt_num(buf, (VOL->rate + 500) / 1000);
    cat(p, "KHZ");
    text(86, 26, buf, 6, C_GDIM, 1);
    set_marquee();
    lcd_marquee();
    lcd_info();
    lcd_song = shown();
}

/* ---- Playlist ------------------------------------------------------------------ */
static void draw_row(int i) {
    if (!VISIBLE(i)) return;
    int y = ROW_Y(i), sel = i == cursor, playing = state != STOP && i == cur;
    fill(4, y, 113, 10, sel ? C_SEL : 0);
    text(7, y + 2, song(i)->name, 18, playing ? C_WHITE : C_GREEN, 1);
}

static void draw_list(void) {
    int n = VOL->nsongs;
    fill(4, LIST_Y, 116, 70, 0);
    for (int i = top; i < top + ROWS && i < n; ++i) draw_row(i);
    if (n > ROWS) {                                /* scroll bar */
        int h = 70 * ROWS / n, y = LIST_Y + (70 - h) * top / (n - ROWS);
        fill(118, y, 2, h, C_GDIM);
    }
}

/* ---- Cover / spectrum analyzer ------------------------------------------------------ */
static void draw_cover(void) {
    const u16 *src = (const u16 *)(assets + song(shown())->cover_off);
    for (int y = 0; y < 112; ++y) {
        REG32(REG_DMA3SAD) = (u32)(src + y * 112);
        REG32(REG_DMA3DAD) = (u32)&VRAM[(ART_Y + y) * 240 + ART_X];
        REG32(REG_DMA3CNT) = 112 | (0x8000u << 16);
        if ((y & 15) == 15) pump();
    }
    art_song = shown();
}

static void viz_clear(void) {
    fill(ART_X, ART_Y, 112, 112, 0);
    for (int y = VIZ_BOTTOM - 100; y <= VIZ_BOTTOM; y += 10)   /* faint scale lines */
        for (int x = ART_X; x < ART_X + 112; x += 2) VRAM[y * 240 + x] = RGB(3, 4, 5);
    for (int i = 0; i < BANDS; ++i) bar_h[i] = peak_h[i] = peak_t[i] = 0;
    art_song = -1;
}

static void draw_art(void) { if (view) viz_clear(); else draw_cover(); }

static u16 viz_bg(int y) { return ((VIZ_BOTTOM - y) % 10 == 0) ? RGB(3, 4, 5) : 0; }

static void update_viz(void) {
    if (!view || state == STOP) return;
    const Song *s = song(cur);
    u32 f = played / VIZ_SAMPLES;
    if (f >= s->nviz) f = s->nviz - 1;
    const u8 *lv = assets + s->viz_off + f * BANDS;
    for (int i = 0; i < BANDS; ++i) {
        int x = ART_X + 1 + i * 4;
        int target = state == PLAY ? lv[i] : bar_h[i];
        int old = bar_h[i], h = target > old - 3 ? target : old - 3;
        if (h < 0) h = 0;
        if (peak_h[i] > old) {                     /* erase the old peak dot */
            int y = VIZ_BOTTOM - peak_h[i] - 1;
            for (int k = 0; k < 3; ++k) VRAM[y * 240 + x + k] = viz_bg(y);
        }
        if (h > old) for (int y = old; y < h; ++y) hfill(x, VIZ_BOTTOM - y, 3, vizcol[111 - y]);
        else for (int y = h; y < old; ++y) {
            int yy = VIZ_BOTTOM - y;
            for (int k = 0; k < 3; ++k) VRAM[yy * 240 + x + k] = viz_bg(yy);
        }
        bar_h[i] = h;
        if (h >= peak_h[i]) { peak_h[i] = h; peak_t[i] = 12; }
        else if (peak_t[i] > 0) peak_t[i]--;
        else peak_h[i] -= peak_h[i] > 1 ? 2 : 1;
        if (peak_h[i] > h) hfill(x, VIZ_BOTTOM - peak_h[i] - 1, 3, C_PEAK);
    }
}

/* ---- Seek bar --------------------------------------------------------------------- */
static void draw_seek(int px) {
    fill_bg(3, SEEK_Y - 2, 234, 9);
    panel(4, SEEK_Y, 232, 5, C_DARK);
    hfill(5, SEEK_Y + 2, px, C_GDIM);
    int kx = 4 + px;
    if (kx > 226) kx = 226;
    fill(kx + 1, SEEK_Y - 1, 8, 5, C_MID);
    bevel(kx, SEEK_Y - 2, 10, 7, 1);
    hfill(kx + 3, SEEK_Y + 1, 4, C_LIGHT);
}

static void update_time(void) {
    u32 total = song(shown())->nsamples;
    int px = state == STOP ? 0 : (int)((played >> 4) * 222 / ((total >> 4) + 1));
    if (px > 222) px = 222;
    if (px != last_px) { draw_seek(px); last_px = px; }
    int sec = elapsed_secs();
    if (sec != last_sec) { lcd_time(); last_sec = sec; }
}

static void show_toast(const char *s, int frames) {
    char *p = toast; int n = 0;
    while (*s && n < 19) { *p++ = *s++; ++n; }
    *p = 0;
    toast_timer = frames;
    lcd_marquee();
}

/* Bring the LCD, cover and playlist in line with what is shown. */
static void refresh(void) {
    if (lcd_song != shown()) draw_lcd();
    else { lcd_icon(); lcd_info(); }
    if (!view && art_song != shown()) draw_cover();
    last_px = last_sec = -1;
}

static void set_cursor(int c);

/* ---- Playback control --------------------------------------------------------------- */
static void play(int i) {
    audio_on = 0;
    int old = cur, was = state;
    cur = i;
    state = PLAY;
    const Song *s = song(i);
    dec_ptr = assets + s->audio_off;
    dec_end = s->nblocks;
    audio_at(0);
    audio_on = 1;
    if (was != STOP && old != i) draw_row(old);
    if (cursor != i) set_cursor(i);             /* the playlist follows the playing track */
    draw_row(i);
    if (view) viz_clear();
    refresh();
}

static void stop(void) {
    audio_on = 0;
    state = STOP;
    dec_end = 0;
    draw_row(cur);
    if (view) viz_clear();
    refresh();
}

static int pick_next(int step) {
    int n = VOL->nsongs;
    if (mode == M_SHUFFLE && n > 1) {
        int r;
        do r = rnd() % n; while (r == cur);
        return r;
    }
    return (cur + step + n) % n;
}

static void song_ended(void) {
    int n = VOL->nsongs;
    if (mode == M_ONE) play(cur);
    else if (mode == M_ONCE && cur == n - 1) stop();
    else play(pick_next(1));
}

static void seek(int secs) {
    const Song *s = song(cur);
    s32 pos = (s32)played + secs * (s32)VOL->rate;
    if (pos < 0) pos = 0;
    if ((u32)pos >= s->nsamples) pos = s->nsamples - 1;
    u32 b = (u32)pos / BLOCK;
    if (b >= s->nblocks) b = s->nblocks - 1;
    audio_at(b);
    for (int i = 0; i < BANDS; ++i) peak_t[i] = 0;
}

static void set_cursor(int c) {
    int old = cursor, old_top = top;
    cursor = c;
    if (cursor < top) top = cursor;
    if (cursor >= top + ROWS) top = cursor - ROWS + 1;
    if (top != old_top) draw_list();
    else { draw_row(old); draw_row(cursor); }
}

static void move_cursor(int d) {
    int n = VOL->nsongs;
    set_cursor((cursor + d + n) % n);
    if (state == STOP) refresh();
}

static int repeat(u32 mask, int *held) {
    if (keys_new & mask) { *held = 0; return 1; }
    if (!(keys & mask)) { *held = 0; return 0; }
    if (++*held >= 18) { *held = 13; return 1; }
    return 0;
}

static void handle_input(void) {
    if (keys_new) rng ^= frame * 2654435761u;
    if (repeat(K_UP, &hold_ud)) move_cursor(-1);
    else if (repeat(K_DOWN, &hold_ud)) move_cursor(1);
    if (keys_new & K_A) play(cursor);
    if (keys_new & K_B) {
        if (view) { view = 0; draw_art(); draw_hints(); }
        else if (state != STOP) { stop(); show_toast("STOPPED", 50); }
    }
    if (keys_new & K_START) {
        if (state == STOP) play(cursor);
        else if (state == PLAY) { state = PAUSE; audio_on = 0; lcd_icon(); show_toast("PAUSED", 60); }
        else { state = PLAY; audio_on = 1; lcd_icon(); show_toast("PLAY", 40); }
    }
    if (keys_new & K_SELECT) {
        mode = (mode + 1) % NUM_MODES;
        lcd_info();
        char buf[24];
        cat(cat(buf, "MODE: "), mode_names[mode]);
        show_toast(buf, 60);
    }
    if (keys_new & K_R) {
        play(state == STOP ? cursor : pick_next(1));
        show_toast("NEXT TRACK >>", 45);
    }
    if (keys_new & K_L) {
        if (state != STOP && played / VOL->rate >= 3) { seek(-100000); show_toast("<< RESTART", 45); }
        else { play(state == STOP ? cursor : pick_next(-1)); show_toast("<< PREVIOUS", 45); }
    }
    if (!view) {
        if (keys_new & (K_LEFT | K_RIGHT)) { view = 1; draw_art(); draw_hints(); }
    } else if (state != STOP) {
        if (repeat(K_RIGHT, &hold_lr)) seek(SKIP_SECS);
        else if (repeat(K_LEFT, &hold_lr)) seek(-SKIP_SECS);
    }
}

int main(void) {
    REG16(REG_WAITCNT) = 0x4317;
    REG16(REG_DISPCNT) = 0x0403;                   /* mode 3, BG2 */
    /* sound: Direct Sound A, 100%, both speakers, timer 0, FIFO reset */
    REG16(REG_SOUNDCNT_X) = 0x80;
    REG16(REG_SOUNDCNT_L) = 0;
    REG16(REG_SOUNDCNT_H) = 0x0B04;
    REG16(REG_TM0CNT_L) = 65536 - VOL->reload;
    REG16(REG_TM1CNT_L) = 65536 - 16;
    REG16(REG_TM1CNT_H) = 0xC4;                    /* cascade, IRQ, on */
    REG16(REG_TM0CNT_H) = 0x80;
    REG32(ISR_VECTOR) = (u32)isr;
    REG16(REG_DISPSTAT) = 8;
    REG16(REG_IE) = IRQ_VBLANK | IRQ_TIMER1;
    REG16(REG_IME) = 1;

    draw_skin();
    draw_list();
    draw_lcd();
    draw_art();
    draw_seek(0);
    show_toast("PRESS A TO PLAY", 240);
    u32 prev = 0;
    for (;;) {
        vblank_wait();
        frame++;
        keys = ~REG16(REG_KEYINPUT) & 0x3FF;
        keys_new = keys & ~prev;
        prev = keys;
        pump();
        handle_input();
        pump();
        if (state == PLAY && dec_block >= dec_end && wr - rd < 16) song_ended();
        update_viz();
        update_time();
        update_buttons();
        if (toast_timer > 0) { if (--toast_timer == 0) lcd_marquee(); }
        else if (marquee_len > 18 && (frame & 1)) { marquee_x++; lcd_marquee(); }
        pump();
    }
}
