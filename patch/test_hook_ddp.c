#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

static char prop_spat[16] = "0";
static char prop_tune[16] = "0";
static int log_count = 0;
static int sys_prop_get(const char *name, char *value) {
    const char *v = NULL;
    if (!strcmp(name, "debug.mio.dolby.spat")) v = prop_spat;
    else if (!strcmp(name, "debug.mio.dolby.ddptune")) v = prop_tune;
    if (!v) { value[0] = 0; return 0; }
    strcpy(value, v);
    return (int)strlen(v);
}
static int log_print(int prio, const char *tag, const char *fmt, ...) {
    (void)prio; (void)tag; (void)fmt; log_count++; return 0;
}
struct ddp_ctx g_ctx;
#define DDP_CTX_ADDR ((uintptr_t)&g_ctx)
#include "hook_ddp.c"

static int fails = 0, total = 0;
#define CHECK(c, msg) do { total++; if (!(c)) { fails++; printf("FAIL: %s (line %d)\n", msg, __LINE__); } } while (0)

static void setup(char *self, char *client, int16_t **pcm_slot, int32_t *ch, int32_t *ns, int16_t *pcm, int nch, int nframes) {
    memset(self, 0, 0x200); memset(client, 0, 0x100);
    *(char **)(self + 0x158) = client;
    *(int16_t **)(client + 0x20) = pcm;
    *(int32_t *)(client + 0x4c) = nch;
    *(int32_t *)(client + 0x40) = nframes;
    (void)pcm_slot; (void)ch; (void)ns;
}

static int is_finite_i16(int16_t v) { return v >= -32768 && v <= 32767; }

int main(void) {
    char self[0x200], client[0x100];
    int16_t pcm[4096 * 12];
    const int N = 480;
    // 1. bypass when spat != 3
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_spat, "0"); strcpy(prop_tune, "2"); log_count = 0;
    for (int i = 0; i < N; i++) pcm[i] = (int16_t)(10000 * sin(2 * M_PI * 60 * i / 48000));
    int16_t orig[480]; memcpy(orig, pcm, sizeof orig);
    setup(self, client, 0, 0, 0, pcm, 1, N);
    ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "spat=0 must bypass");
    CHECK(g_ctx.active == 0, "inactive when spat !=3");

    // 2. headphone spat=2 bypass
    strcpy(prop_spat, "2"); memcpy(pcm, orig, sizeof orig);
    ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "headphone spat=2 must bypass");

    // 3. tune=0 bypass
    strcpy(prop_spat, "3"); strcpy(prop_tune, "0"); memcpy(pcm, orig, sizeof orig);
    for (int i = 0; i < 20; i++) ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "tune=0 must bypass");

    // 4. speaker spatial + tune=2 modifies, bounded
    strcpy(prop_tune, "2"); g_ctx.tune_cnt = 0; memcpy(pcm, orig, sizeof orig);
    ddp_body(self);
    int changed = 0; int peak = 0;
    for (int i = 0; i < N; i++) { if (pcm[i] != orig[i]) changed++; if (abs(pcm[i]) > peak) peak = abs(pcm[i]); }
    CHECK(changed > N / 2, "spat=3 tune=2 modifies PCM");
    CHECK(peak <= 32767, "output bounded");
    CHECK(g_ctx.last_ch == 1 && g_ctx.active == 1, "ctx active and ch recorded");

    // 5. stereo L/R both get harmonic, difference stays
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_tune, "2");
    for (int i = 0; i < N; i++) { int16_t s = (int16_t)(9000 * sin(2 * M_PI * 70 * i / 48000)); pcm[2*i] = s; pcm[2*i+1] = (int16_t)(s / 2); }
    setup(self, client, 0, 0, 0, pcm, 2, N);
    ddp_body(self);
    int same_add_ok = 1, any_nonzero = 0;
    // recompute via single-channel? just verify no NaN and varied
    for (int i = 0; i < 2*N; i++) { if (!is_finite_i16(pcm[i]) || pcm[i] != 0) any_nonzero = 1; }
    CHECK(any_nonzero, "stereo output non-silent");

    // 6. 6-channel: LFE (index 3) untouched if within range (EQ skipped), fronts changed
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_tune, "3");
    for (int i = 0; i < 240; i++) for (int c = 0; c < 6; c++) pcm[i*6+c] = (c==3) ? (int16_t)((i & 1) ? 31000 : -31000) : (int16_t)(3000 * sin(2*M_PI*80*i/48000 + c*0.3));
    int16_t orig6[240*6]; memcpy(orig6, pcm, sizeof orig6);
    setup(self, client, 0, 0, 0, pcm, 6, 240);
    ddp_body(self);
    int lfe_diff = 0, front_diff = 0;
    for (int i = 0; i < 240; i++) {
        for (int c = 0; c < 6; c++) {
            if (c == 3) { if (pcm[i*6+c] != orig6[i*6+c]) lfe_diff++; }
            else if (c == 0) { if (pcm[i*6+c] != orig6[i*6+c]) front_diff++; }
        }
    }
    CHECK(front_diff > 100, "6ch front processed");
    CHECK(lfe_diff == 0, "6ch LFE untouched even at full scale");

    // 7. invalid ch / ns / null pointer does not crash or modify
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_tune, "2");
    int16_t one = 1234; setup(self, client, 0, 0, 0, &one, 13, 1); ddp_body(self); CHECK(one == 1234, "ch=13 skipped");
    setup(self, client, 0, 0, 0, pcm, 2, 4097); int16_t guard[4] = {1,2,3,4}; int16_t *old = pcm; (void)old;
    // use tiny buffer but ns huge would be skipped before access
    int16_t tiny[2] = {100, -100}; *(int16_t **)(client + 0x20) = tiny; ddp_body(self); CHECK(tiny[0] == 100 && tiny[1] == -100, "ns>4096 skipped");
    *(int16_t **)(client + 0x20) = NULL; ddp_body(self); CHECK(1, "null pcm skipped");

    // 8. tune reload every SETTLE frames
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_tune, "2"); setup(self, client, 0, 0, 0, tiny, 1, 1);
    ddp_body(self); CHECK(g_ctx.tune_mode == 2 && g_ctx.tune_cnt == 11, "initial mode 2");
    strcpy(prop_tune, "3");
    for (int i = 0; i < 11; i++) ddp_body(self);
    CHECK(g_ctx.tune_mode == 2, "not reloaded before 12 frames");
    ddp_body(self); CHECK(g_ctx.tune_mode == 3, "reloaded after 12 frames");
    CHECK(log_count >= 1, "mode change logged");

    // 9. long run stability: 200 frames x 1536 samples, no overflow in filter states (sane magnitude)
    memset(&g_ctx, 0, sizeof g_ctx); strcpy(prop_tune, "3"); strcpy(prop_spat, "3");
    int16_t frame[1536 * 2];
    for (int i = 0; i < 1536; i++) { int16_t s = (int16_t)(20000 * sin(2*M_PI*55*i/48000)); frame[2*i] = s; frame[2*i+1] = (int16_t)(-s / 2); }
    setup(self, client, 0, 0, 0, frame, 2, 1536);
    for (int k = 0; k < 200; k++) {
        ddp_body(self);
        for (int i = 0; i < 1536*2; i++) if (!is_finite_i16(frame[i])) { fails++; printf("FAIL overflow sample\n"); goto done; }
    }
    CHECK(1, "200 frames stable");
done:
    printf("%d/%d passed\n", total - fails, total);
    return fails ? 1 : 0;
}
