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

static void setup(char *self, char *client, int16_t *pcm, int nch, int nframes) {
    memset(self, 0, 0x200); memset(client, 0, 0x100);
    *(char **)(self + 0x158) = client;
    *(int16_t **)(client + 0x20) = pcm;
    *(int32_t *)(client + 0x4c) = nch;
    *(int32_t *)(client + 0x40) = nframes;
}

static void dirty_ctx(void) { memset(&g_ctx, 0xA5, sizeof g_ctx); }
static int ctx_is_dirty(void) {
    const unsigned char *p = (const unsigned char *)&g_ctx;
    for (size_t i = 0; i < sizeof g_ctx; i++)
        if (p[i] != 0xA5) return 0;
    return 1;
}

static int is_finite_i16(int16_t v) { return v >= -32768 && v <= 32767; }

int main(void) {
    char self[0x200], client[0x100];
    int16_t pcm[4096 * 12];
    const int N = 480;
    for (int i = 0; i < N; i++) pcm[i] = (int16_t)(10000 * sin(2 * M_PI * 60 * i / 48000));
    int16_t orig[480]; memcpy(orig, pcm, sizeof orig);

    // 1. spat != 3：完全不碰状态区
    dirty_ctx(); strcpy(prop_spat, "0"); strcpy(prop_tune, "2"); log_count = 0;
    setup(self, client, pcm, 1, N);
    ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "spat=0 must bypass");
    CHECK(ctx_is_dirty(), "spat=0 must not touch ctx");

    // 2. 耳机 spat=2：同样不碰状态区
    dirty_ctx(); strcpy(prop_spat, "2"); setup(self, client, pcm, 1, N);
    ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "headphone spat=2 must bypass");
    CHECK(ctx_is_dirty(), "spat=2 must not touch ctx");

    // 3. tune=0：不碰状态区
    dirty_ctx(); strcpy(prop_spat, "3"); strcpy(prop_tune, "0"); setup(self, client, pcm, 1, N);
    for (int i = 0; i < 20; i++) ddp_body(self);
    CHECK(memcmp(pcm, orig, sizeof orig) == 0, "tune=0 must bypass");
    CHECK(ctx_is_dirty(), "tune=0 must not touch ctx");

    // 4. 状态区是垃圾（模拟扩展 .bss 没清零）：magic 校验后自动初始化并正常工作
    dirty_ctx(); strcpy(prop_tune, "2"); log_count = 0; setup(self, client, pcm, 1, N);
    ddp_body(self);
    int changed = 0; int peak = 0;
    for (int i = 0; i < N; i++) { if (pcm[i] != orig[i]) changed++; if (abs(pcm[i]) > peak) peak = abs(pcm[i]); }
    CHECK(g_ctx.magic == CTX_MAGIC, "dirty ctx reinitialized with magic");
    CHECK(changed > N / 2, "spat=3 tune=2 modifies PCM");
    CHECK(peak <= 32767, "output bounded");
    CHECK(g_ctx.last_ch == 1 && g_ctx.active == 1 && g_ctx.tune_mode == 2, "ctx active/mode/ch recorded");
    CHECK(log_count >= 2, "ctx init and tune logged");

    // 5. stereo
    dirty_ctx(); strcpy(prop_tune, "2");
    for (int i = 0; i < N; i++) { int16_t s = (int16_t)(9000 * sin(2 * M_PI * 70 * i / 48000)); pcm[2*i] = s; pcm[2*i+1] = (int16_t)(s / 2); }
    setup(self, client, pcm, 2, N);
    ddp_body(self);
    int any_nonzero = 0;
    for (int i = 0; i < 2*N; i++) { if (!is_finite_i16(pcm[i]) || pcm[i] != 0) any_nonzero = 1; }
    CHECK(any_nonzero, "stereo output non-silent");
    CHECK(g_ctx.magic == CTX_MAGIC, "stereo ctx valid");

    // 6. 6-channel: LFE no EQ but same -4dB trim, fronts processed
    dirty_ctx(); strcpy(prop_tune, "3");
    for (int i = 0; i < 240; i++) for (int c = 0; c < 6; c++) pcm[i*6+c] = (c==3) ? (int16_t)((i & 1) ? 12000 : -12000) : (int16_t)(3000 * sin(2*M_PI*80*i/48000 + c*0.3));
    int16_t orig6[240*6]; memcpy(orig6, pcm, sizeof orig6);
    setup(self, client, pcm, 6, 240);
    ddp_body(self);
    int lfe_bad = 0, front_diff = 0;
    for (int i = LIM_D - 1; i < 240; i++) {
        int ov = orig6[(i-(LIM_D-1))*6+3];
        int expect = (ov * DDP_TRIM_Q12 + 2048) >> 12;
        if (pcm[i*6+3] != expect) lfe_bad++;
        if (pcm[i*6] != orig6[(i-(LIM_D-1))*6]) front_diff++;
    }
    CHECK(front_diff > 100, "6ch front processed");
    CHECK(lfe_bad == 0, "6ch LFE skips EQ but gets -4dB trim (limiter unity)");
    int first_lfe_zero = 1;
    for (int i = 0; i < LIM_D - 1; i++) if (pcm[i*6+3] != 0) first_lfe_zero = 0;
    CHECK(first_lfe_zero, "lookahead ring starts with silence");

    // 7. invalid ch / ns / null pointer skipped
    dirty_ctx(); strcpy(prop_tune, "2");
    int16_t one = 1234; setup(self, client, &one, 13, 1); ddp_body(self); CHECK(one == 1234, "ch=13 skipped");
    int16_t tiny[2] = {100, -100}; setup(self, client, tiny, 2, 4097); ddp_body(self); CHECK(tiny[0] == 100 && tiny[1] == -100, "ns>4096 skipped");
    setup(self, client, NULL, 2, 100); ddp_body(self); CHECK(1, "null pcm skipped");

    // 8. 切档立即生效并打日志（不再等 12 帧）
    dirty_ctx(); strcpy(prop_tune, "2"); setup(self, client, tiny, 1, 1);
    ddp_body(self);
    CHECK(g_ctx.tune_mode == 2, "initial mode 2");
    int logs_before = log_count;
    strcpy(prop_tune, "3");
    ddp_body(self);
    CHECK(g_ctx.tune_mode == 3 && g_ctx.active == 1, "mode switch immediate");
    CHECK(log_count > logs_before, "mode change logged");
    // 非法档位属性按 0 处理，不碰状态区
    dirty_ctx(); strcpy(prop_tune, "9"); setup(self, client, tiny, 1, 1); ddp_body(self);
    CHECK(ctx_is_dirty(), "invalid tune treated as off, ctx untouched");

    // 9. long run stability
    dirty_ctx(); strcpy(prop_tune, "3"); strcpy(prop_spat, "3");
    int16_t frame[1536 * 2];
    for (int i = 0; i < 1536; i++) { int16_t s = (int16_t)(20000 * sin(2*M_PI*55*i/48000)); frame[2*i] = s; frame[2*i+1] = (int16_t)(-s / 2); }
    setup(self, client, frame, 2, 1536);
    for (int k = 0; k < 200; k++) {
        ddp_body(self);
        for (int i = 0; i < 1536*2; i++) if (!is_finite_i16(frame[i])) { fails++; printf("FAIL overflow sample\n"); goto done; }
    }
    CHECK(1, "200 frames stable");

    // 10. 前瞻限幅：满幅正弦加 +9dB EQ 不再削平顶，输出峰值被包络压到 0.85FS 附近
    dirty_ctx(); strcpy(prop_tune, "3"); strcpy(prop_spat, "3");
    const int LN = 4096;
    for (int i = 0; i < LN; i++) {
        int16_t s = (int16_t)(32767 * sin(2 * M_PI * 1000 * i / 48000));
        pcm[2*i] = s; pcm[2*i+1] = s;
    }
    setup(self, client, pcm, 2, LN);
    ddp_body(self);
    int lpeak = 0, flat = 0;
    for (int i = 0; i < LN; i++) {
        for (int c = 0; c < 2; c++) {
            int v = pcm[2*i+c];
            if (abs(v) > lpeak) lpeak = abs(v);
            if (v >= 32767 || v <= -32768) flat++;
        }
    }
    CHECK(flat == 0, "limiter prevents hard-clipped flat tops");
    CHECK(lpeak <= 24900, "limiter peak held near 0.75FS");
    CHECK(g_ctx.lim_g < LIM_ONE && g_ctx.lim_g > 0, "limiter gain reduced for loud input");

    // 11. 小信号默认不压：限幅增益回到 1.0 附近，EQ 增益完整生效
    dirty_ctx(); strcpy(prop_tune, "3");
    for (int i = 0; i < 2048; i++) {
        int16_t s = (int16_t)(500 * sin(2 * M_PI * 1000 * i / 48000));
        pcm[2*i] = s; pcm[2*i+1] = s;
    }
    setup(self, client, pcm, 2, 2048);
    ddp_body(self);
    CHECK(g_ctx.lim_g == LIM_ONE, "quiet signal keeps unity limiter gain");
    int qpeak = 0;
    for (int i = 0; i < 4096; i++) { int v = abs(pcm[i]); if (v > qpeak) qpeak = v; }
    CHECK(qpeak > 600, "quiet signal still receives EQ gain after -4dB trim");

    // 12. 5.1 各声道同相大信号：单声道各自不超也要防空间音频向下混音相加超限
    dirty_ctx(); strcpy(prop_tune, "2"); strcpy(prop_spat, "3");
    const int LN6 = 4096;
    for (int i = 0; i < LN6; i++) {
        int16_t s = (int16_t)(20000 * sin(2 * M_PI * 120 * i / 48000));
        for (int c = 0; c < 6; c++) pcm[6*i+c] = s;
    }
    setup(self, client, pcm, 6, LN6);
    ddp_body(self);
    int p6 = 0; double dpeak = 0;
    for (int i = LIM_D; i < LN6; i++) {
        int v[6];
        for (int c = 0; c < 6; c++) { v[c] = pcm[6*i+c]; if (abs(v[c]) > p6) p6 = abs(v[c]); }
        double dl = v[0] + 0.70710678 * v[2] + 0.70710678 * v[4] + v[3];
        double dr = v[1] + 0.70710678 * v[2] + 0.70710678 * v[5] + v[3];
        if (fabs(dl) > dpeak) dpeak = fabs(dl);
        if (fabs(dr) > dpeak) dpeak = fabs(dr);
    }
    CHECK(p6 <= 24850, "5.1 per-channel peak bounded");
    CHECK(dpeak <= 25100.0, "5.1 stereo downmix peak bounded");
    CHECK(g_ctx.lim_g < LIM_ONE, "5.1 limiter engaged");

    // 13. 满幅 60Hz 低频连续压限：释放够慢，增益不跟着低频周期大幅抖动
    dirty_ctx(); strcpy(prop_tune, "3"); strcpy(prop_spat, "3");
    int16_t mono[2] = {0, 0};
    setup(self, client, mono, 2, 1);
    int gmin = LIM_ONE, gmax = 0;
    for (int i = 0; i < 2400; i++) {
        int16_t s = (int16_t)(32767 * sin(2 * M_PI * 60 * i / 48000));
        mono[0] = s; mono[1] = s;
        ddp_body(self);
        if (i >= 1200) {
            if (g_ctx.lim_g < gmin) gmin = g_ctx.lim_g;
            if (g_ctx.lim_g > gmax) gmax = g_ctx.lim_g;
        }
    }
    printf("low-freq limiter gain ripple: %d (g %d..%d)\n", gmax - gmin, gmin, gmax);
    CHECK(g_ctx.lim_g < LIM_ONE, "loud 60Hz engages limiter");
    CHECK(gmax - gmin < 500, "hold+slow release keeps bass limiter gain steady");
    // 14. 最大输出声道门限：空间音频没开时 E-AC3-JOC 只能交 2 声道，避免蓝牙下掉进只连扬声器的 SPATIALIZER 线程
    {
        char cfg[0x20];
        memset(cfg, 0, sizeof cfg);
        *(int32_t *)(cfg + 0x0c) = 0x80;   // 蓝牙 A2DP
        *(int32_t *)(cfg + 0x14) = 12;     // 原厂 7.1.4
        strcpy(prop_spat, "0");
        CHECK(ddp_chan_limit(cfg) == 2, "spat=0 limits 12ch E-AC3 to stereo");
        strcpy(prop_spat, "1");
        CHECK(ddp_chan_limit(cfg) == 12, "spat=1 keeps multichannel");
        strcpy(prop_spat, "2");
        CHECK(ddp_chan_limit(cfg) == 12, "spat=2 keeps multichannel for headphone spatial");
        strcpy(prop_spat, "3");
        CHECK(ddp_chan_limit(cfg) == 12, "spat=3 keeps multichannel for speaker spatial");
        prop_spat[0] = 0;
        CHECK(ddp_chan_limit(cfg) == 2, "missing spat limits to stereo");
        strcpy(prop_spat, "0");
        *(int32_t *)(cfg + 0x14) = 6;
        CHECK(ddp_chan_limit(cfg) == 2, "spat=0 limits 5.1 to stereo too");
        *(int32_t *)(cfg + 0x14) = 2;
        CHECK(ddp_chan_limit(cfg) == 2, "stereo stays stereo");
        *(int32_t *)(cfg + 0x14) = 12;
        *(int32_t *)(cfg + 0x0c) = 0x400;  // HDMI 保留原厂多声道
        CHECK(ddp_chan_limit(cfg) == 12, "HDMI is never limited");
        CHECK(ddp_chan_limit(NULL) == 2, "NULL config safely returns stereo");
    }

done:
    printf("%d/%d passed\n", total - fails, total);
    return fails ? 1 : 0;
}