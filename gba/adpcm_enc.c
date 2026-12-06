/* IMA ADPCM encoder for the GBA jukebox.
   stdin: signed 16-bit mono samples. stdout: blocks of BLOCK samples, each
   4 header bytes (predictor s16, step index u8, 0) + BLOCK/2 bytes, low nibble first.
   The decoder in main.c must use exactly the same arithmetic. */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#define BLOCK 512
static const int16_t steps[89] = {7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,
 80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,
 963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,
 6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767};
static const int8_t idxadj[8] = {-1,-1,-1,-1,2,4,6,8};
static int decode1(int *pred, int *index, int code) {
	int step = steps[*index], diff = step >> 3;
	if (code & 1) diff += step >> 2;
	if (code & 2) diff += step >> 1;
	if (code & 4) diff += step;
	int p = (code & 8) ? *pred - diff : *pred + diff;
	if (p > 32767) p = 32767; if (p < -32768) p = -32768;
	*pred = p;
	int i = *index + idxadj[code & 7];
	*index = i < 0 ? 0 : i > 88 ? 88 : i;
	return p;
}
int main(void) {
	int16_t in[BLOCK]; uint8_t out[4 + BLOCK / 2];
	int pred = 0, index = 0;
	size_t n;
	while ((n = fread(in, 2, BLOCK, stdin)) > 0) {
		for (size_t i = n; i < BLOCK; ++i) in[i] = 0;
		out[0] = pred & 255; out[1] = (pred >> 8) & 255; out[2] = index; out[3] = 0;
		for (int i = 0; i < BLOCK; ++i) {
			/* pick the code (of 16) whose result is closest, looking one sample ahead */
			int best = 0; long bestErr = -1;
			for (int c = 0; c < 16; ++c) {
				int p = pred, x = index;
				long e = labs((long)decode1(&p, &x, c) - in[i]);
				if (i + 1 < BLOCK) {
					long e2 = -1;
					for (int c2 = 0; c2 < 16; ++c2) {
						int p2 = p, x2 = x;
						long d = labs((long)decode1(&p2, &x2, c2) - in[i + 1]);
						if (e2 < 0 || d < e2) e2 = d;
					}
					e = e * e + e2 * e2;
				} else e = e * e;
				if (bestErr < 0 || e < bestErr) { bestErr = e; best = c; }
			}
			decode1(&pred, &index, best);
			if (i & 1) out[4 + i / 2] |= best << 4; else out[4 + i / 2] = best;
		}
		fwrite(out, 1, sizeof out, stdout);
	}
	return 0;
}
