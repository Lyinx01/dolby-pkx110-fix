/*
 * E-AC3 外放空间音频补偿（libcodec2_soft_ddpdec_dolby.so）：
 *   系统空间音频用扬声器处理（debug.mio.dolby.spat=3）时，E-AC3 的 PCM 会走
 *   SPATIALIZER 线程，不再经过杜比 DAP 音效；这里在解码器输出端补上：
 *     - 与 AC4_TUNE 同源的响度/音色补偿（+6/7.5/9 dB、低架、560 Hz 去闷，限幅前再整体 -4 dB）；
 *     - 虚拟低频：取前左右 + LFE 的低频，软削波后整流产生 2/3 次谐波，
 *       90 Hz 高通去掉原低频/直流，650 Hz 低通去毛刺，再混回前左右；
 *     - 只处理 E-AC3 解码器最终 PCM，不影响耳机空间音频和普通扬声器 DAP 路径。
 *   debug.mio.dolby.ddptune=0 关闭，1 清澈，2 贴近杜比（默认），3 高响厚实；
 *   每帧重读，切换无需重启。多声道时 LFE 不做均衡/虚拟低频，但同样参加
 *   -4 dB 回调和前瞻限幅；5.1/7.1 会按近似向下混音合算左右峰值，防止声道相加超限。
 *
 * 1.3.9 改动：
 *   - 不再接管 AProcessor::process 调用（原先前置 hook 要手工搬第 9 个栈参数并
 *     重新调用原函数，任何 ABI/栈/PAC 细节都可能把整个解码器带崩）。现在只在
 *     原调用返回成功后，改掉紧随其后的 cbnz 指令进 hook，原函数调用保持原样；
 *   - 只有 spat=3 且 ddptune 非 0 才碰状态区；普通/耳机/关闭档完全不读不写 ctx，
 *     所以即使状态区映射或初始化异常也不会影响正常 E-AC3 解码；
 *   - 状态区加 magic 校验，首次使用时显式清零（不依赖扩展 .bss 已被加载器清零）。
 *
 * 编译约束：-Oz -mgeneral-regs-only -ffreestanding，放在 0x2c0200 之后的代码段空白区，
 * 零重定位、零 .data/.bss；状态放在原 .bss 末尾扩展区（0x2cc0c0）。
 */
#include <stddef.h>
#include <stdint.h>

#ifndef LOCAL
#define LOCAL __attribute__((visibility("hidden")))
#endif

extern LOCAL int sys_prop_get(const char *name, char *value);
extern LOCAL int log_print(int prio, const char *tag, const char *fmt, ...);

#define TAG        "DolbyFix"
#define MAX_CH     12
#define MAX_SAMP   4096
#define CTX_MAGIC  0x44445031u   /* 'DDP1' */
#define LIM_D      24            /* 0.5 ms 前瞻/延迟（48 kHz） */
#define LIM_HOLD   1440          /* 30 ms 峰值保持：低频连续压限时增益不随波形来回抖动 */
#define LIM_MAX    24576         /* 峰值门限 0.75 FS（-2.5 dBFS）：多声道下混/真峰值再留 2.5 dB 余量 */
#define LIM_ONE    65536         /* Q16 增益 1.0 */
#define DDP_TRIM_Q12 2584        /* 响度总增益统一压低 4.0 dB（2584/4096 = 0.631）；三档同比例保留音色/档位差 */

struct ddp_ctx {
    uint32_t magic;          /* CTX_MAGIC：校验扩展 .bss 已初始化 */
    uint32_t tune_mode;      /* 0 关闭 / 1 清澈 / 2 贴近杜比 / 3 高响厚实 */
    uint32_t active;         /* 滤波器状态是否对应当前这首 */
    uint32_t last_ch;
    uint32_t pad[3];
    int32_t  lim_hold;       /* 限幅保持计数（样本） */
    int64_t  eq_z[MAX_CH][2][2];
    int64_t  vb_lp_z[2];     /* 110 Hz 低通，取低频基波 */
    int64_t  vb_hp_z[2];     /* 90 Hz 高通，去整流后的直流与次低频 */
    int64_t  vb_lp2_z[2];    /* 650 Hz 低通，去掉高频毛刺 */
    int32_t  lim_g;          /* Q16 当前限幅增益 */
    int32_t  lim_idx;
    int32_t  lim_pk[LIM_D];  /* 每个延迟格最近一次样本的峰值（不含 LFE） */
    int32_t  lim_buf[LIM_D][MAX_CH]; /* 延迟样本（EQ + 虚拟低频后的 32 位值） */
};

typedef char ddp_ctx_size_check[(sizeof(struct ddp_ctx) <= 0xf00) ? 1 : -1];

/*
 * 状态区由 hook_ddp.ld 的 .bss.ctx 固定在原库 .bss 末尾 0x2cc0c0。
 * 必须通过符号引用（编译器生成 adrp/add 页相对地址，自动带 load_bias），
 * 不能写成整数常量强转：那样会生成 movz/movk 绝对地址 0x2cc0c0，
 * 库在真机被加载到高地址（如 0x75f0131000）时会直接读 0x2cc0c0 触发 SIGSEGV。
 */
#ifdef DDP_CTX_ADDR
#define DDP_CTX_PTR ((struct ddp_ctx *)DDP_CTX_ADDR)
#else
struct ddp_ctx ddp_ctx_mem LOCAL __attribute__((section(".bss.ctx"), used));
#define DDP_CTX_PTR (&ddp_ctx_mem)
#endif

static int prop_is(const char *name, char c)
{
    char v[92];
    return sys_prop_get(name, v) == 1 && v[0] == c;
}

/* 只在扬声器正在处理空间音频时生效；耳机（1/2）和其它状态一律不碰 */
static int spat_speaker(void)
{
    return prop_is("debug.mio.dolby.spat", '3');
}

static uint32_t read_tune(void)
{
    int c = 0;
    char v[92];
    int n = sys_prop_get("debug.mio.dolby.ddptune", v);
    if (n == 1) c = (unsigned char)v[0];
    return (c >= '1' && c <= '3') ? (uint32_t)(c - '0') : 0u;
}

static __attribute__((noinline)) int16_t soft_limit(int32_t v)
{
    const int32_t T = 29491;
    const int32_t K = 3276;
    int32_t av = v < 0 ? -v : v;
    if (av > T) {
        int32_t d = av - T;
        av = T + (int32_t)(((int64_t)K * d) / (d + K));
        v = v < 0 ? -av : av;
    }
    return (int16_t)v;
}

static inline int32_t clamp16(int32_t v)
{
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return v;
}

static inline int32_t iabs32(int32_t v)
{
    return v < 0 ? -v : v;
}

/* 48 kHz 双级 Q28 Biquad，与 hook_ac4.c 的 AC4_TUNE 完全相同（[b0,b1,b2,-a1,-a2]） */
static const int32_t tune_bq[3][2][5] = {
    {
        { 536914812, -1054179066, 517548256, 528358889, -260030172 },
        { 265064826,  -508547880, 244852449, 508547880, -241481818 }
    },
    {
        { 637847549, -1252010166, 614531283, 527984297, -259672331 },
        { 264135618,  -506062731, 243289816, 506062731, -238989977 }
    },
    {
        { 758521736, -1487648746, 729603993, 527858858, -259550313 },
        { 263502508,  -505809833, 243621033, 505809833, -238688085 }
    }
};

/* 虚拟低频滤波器：110 Hz / Q0.707 低通、90 Hz / Q0.707 高通、650 Hz / Q0.707 低通 */
static const int32_t vb_lp_bq[5]  = { 13773, 27546, 13773, 531404890, -263024526 };
static const int32_t vb_hp_bq[5]  = { 266208568, -532417136, 266208568, 532398662, -264000154 };
static const int32_t vb_lp2_bq[5] = { 458014, 916027, 458014, 504606234, -238002833 };

/* 每档的谐波驱动与混入量（Q8）：1 清澈 / 2 贴近杜比 / 3 高响厚实 */
static const int32_t vb_drive_q8[3] = { 384, 448, 512 };
static const int32_t vb_mix_q8[3]   = { 96, 112, 144 };

static inline int64_t bq_run(int64_t z[2], const int32_t c[5], int64_t x)
{
    int64_t y = (c[0] * x + z[0]) >> 28;
    int64_t z0 = c[1] * x + c[3] * y + z[1];
    int64_t z1 = c[2] * x + c[4] * y;
    z[0] = z0;
    z[1] = z1;
    return y;
}

static void reset_filters(struct ddp_ctx *ctx)
{
    volatile uint8_t *p = (volatile uint8_t *)&ctx->eq_z[0][0][0];
    size_t n = sizeof(struct ddp_ctx) - offsetof(struct ddp_ctx, eq_z);
    while (n--)
        *p++ = 0;
    ctx->lim_g = LIM_ONE;
}

static void process_pcm(struct ddp_ctx *ctx, int16_t *pcm, uint32_t ns, uint32_t ch, uint32_t mode)
{
    if (mode < 1 || mode > 3)
        return;
    const int32_t *bq0 = tune_bq[mode - 1][0];
    int32_t drive = vb_drive_q8[mode - 1];
    int32_t mix = vb_mix_q8[mode - 1];
    int lfe = (ch >= 6) ? 3 : -1;

    for (uint32_t s = 0; s < ns; s++) {
        int16_t *frame = pcm + (size_t)s * ch;
        int16_t in[MAX_CH];
        int32_t ov[MAX_CH];
        for (uint32_t c = 0; c < ch; c++)
            in[c] = frame[c];

        /* 1) 响度/音色：每声道独立两级 Biquad，保持线性不过早削波；LFE 原样 */
        for (uint32_t c = 0; c < ch; c++) {
            if ((int)c == lfe) {
                ov[c] = in[c];
                continue;
            }
            int64_t x = (int64_t)in[c] * 4096;
            int64_t *z = ctx->eq_z[c][0];
            const int32_t *co = bq0;
            for (int st = 0; st < 2; st++, z += 2, co += 5)
                x = bq_run(z, co, x);
            ov[c] = (int32_t)((x + 2048) >> 12);
        }

        /* 2) 虚拟低频：用均衡前的原始前左右（多声道再加一半 LFE）取基波，
           不把 EQ 的高增益先推进软削波，避免谐波过载发破 */
        int32_t e0 = in[0];
        int32_t e1 = ch > 1 ? in[1] : e0;
        int32_t src = clamp16((e0 + e1) >> 1);
        if (lfe >= 0)
            src = clamp16(src + (in[lfe] >> 1));
        int64_t y = bq_run(ctx->vb_lp_z, vb_lp_bq, (int64_t)src * 4096);
        int32_t b = clamp16((int32_t)(y >> 12));
        int32_t bn = iabs32(b);
        int32_t d = soft_limit((int32_t)(((int64_t)b * drive) >> 8));
        int32_t rect = d < 0 ? -d : d;
        y = bq_run(ctx->vb_hp_z, vb_hp_bq, (int64_t)rect * 4096);
        int32_t h = clamp16((int32_t)(y >> 12));
        y = bq_run(ctx->vb_lp2_z, vb_lp2_bq, (int64_t)h * 4096);
        int32_t h2 = clamp16((int32_t)(y >> 12));
        int32_t add = (int32_t)(((int64_t)h2 * mix) >> 8);
        /* 低音基波越强，注入按比例收一点（满幅约减半）：低频多的片子不要把限幅器长期压到底，
           否则会听成低频调制/破音；小信号时虚拟低频量与原来相同 */
        int32_t vg = 256 - (bn >> 8);
        if (vg < 128) vg = 128;
        add = (int32_t)(((int64_t)add * vg) >> 8);
        if (ch > 0) ov[0] += add;
        if (ch > 1) ov[1] += add;

        /* 2b) E-AC3 这边 EQ 的响度增益偏高（原为 AC-4 IMS 安静信号设计），
           统一压低 4 dB；LFE 同样回调（但不参与上面的均衡/虚拟低频），
           避免 LFE 相对主声道高出 4 dB 在空间音频下混时顶爆；三档相对关系不变 */
        for (uint32_t c = 0; c < ch; c++)
            ov[c] = (int32_t)(((int64_t)ov[c] * DDP_TRIM_Q12 + 2048) >> 12);

        /* 3) 前瞻限幅：环形缓冲延迟 LIM_D-1 个样本，取整段窗口峰值算目标增益；
           5.1/7.1 再按杜比向下混音近似（L/R + 0.707*(C/Ls/Rs) + LFE + 0.5*(Lb/Rb)）
           检测合成后的左右峰值，防止每个声道都没超、混回扬声器左右时相加超限；
           LFE 也参与检测和增益缩放（不做 EQ，只是不再漏在限幅外）。
           增益比峰值输出提前约 0.5 ms 快压，峰值过后约 170 ms 慢放，
           不放得那么快是为了低频大信号时增益不跟着 60/120 Hz 抖动（听感发破） */
        int idx = ctx->lim_idx;
        int32_t pk = 0;
        for (uint32_t c = 0; c < ch; c++) {
            ctx->lim_buf[idx][c] = ov[c];
            int32_t a = iabs32(ov[c]);
            if (a > pk) pk = a;
        }
        if (ch >= 6) {
            int32_t lf = lfe >= 0 ? ov[lfe] : 0;
            int64_t dl = (int64_t)ov[0] * 256 + (int64_t)ov[2] * 181 +
                         (int64_t)ov[4] * 181 + (int64_t)lf * 256;
            int64_t dr = (int64_t)ov[1] * 256 + (int64_t)ov[2] * 181 +
                         (int64_t)ov[5] * 181 + (int64_t)lf * 256;
            if (ch >= 8) {
                dl += (int64_t)ov[6] * 128;
                dr += (int64_t)ov[7] * 128;
            }
            dl = dl < 0 ? -dl : dl;
            dr = dr < 0 ? -dr : dr;
            int32_t dm = (int32_t)((dl > dr ? dl : dr) >> 8);
            if (dm > pk) pk = dm;
        }
        ctx->lim_pk[idx] = pk;
        if (++idx >= LIM_D) idx = 0;
        ctx->lim_idx = idx;

        int32_t wmax = 0;
        for (int i = 0; i < LIM_D; i++) {
            int32_t a = ctx->lim_pk[i];
            if (a > wmax) wmax = a;
        }
        int32_t tgt = LIM_ONE;
        if (wmax > LIM_MAX)
            tgt = (int32_t)(((int64_t)LIM_MAX * LIM_ONE) / wmax);
        int32_t g = ctx->lim_g;
        if (tgt < g) {
            g -= (g - tgt + 3) >> 2;     /* 约 4 样本时间常数；23 样本前瞻内压到目标 */
            if (g < tgt) g = tgt;
            ctx->lim_hold = LIM_HOLD;
        } else if (g < LIM_ONE) {
            if (ctx->lim_hold > 0) {
                ctx->lim_hold--;
            } else {
                g += (LIM_ONE - g + 8191) >> 13;   /* 约 170 ms 释放，避免低频增益抖动 */
                if (g > LIM_ONE) g = LIM_ONE;
            }
        }
        ctx->lim_g = g;

        /* 4) 输出缓冲里最老的样本（约 0.5 ms 延迟）；全声道统一乘限幅增益 */
        for (uint32_t c = 0; c < ch; c++) {
            int32_t v = ctx->lim_buf[idx][c];
            frame[c] = (int16_t)clamp16((int32_t)(((int64_t)v * g) >> 16));
        }
    }
}

/*
 * 1.3.15：E-AC3-JOC 默认会按播放器请求的 raw.max-channel-count=12 输出 7.1.4。
 * 系统空间音频没开（debug.mio.dolby.spat=0）时，ColorOS 仍把 12 声道音轨塞进
 * SPATIALIZER 输出线程，而该线程的音频补丁还连着扬声器；蓝牙 A2DP 已连接时
 * 扬声器被静音，Apple Music 空间音频就完全没声（bugreport 2026-12-29 12:44）。
 * 这里挂在 DdpDynamicConfig::getMaxOutChannelCount 虚表槽（原函数 0x2a8410，
 * 只读 [x0,#0x14]）：spat 不是 1/2/3（即空间音频没开/状态缺失）且设备不是
 * HDMI 时把最大输出声道压到 2，让解码器自己做立体声下混，走普通 A2DP 混音器。
 * 放在 0x2c0c00 的独立入口，由 build.py 改 vtable 槽的 RELATIVE 加数指过来。
 */
__attribute__((noinline, used, section(".ddpchan"))) LOCAL int ddp_chan_limit(void *cfg)
{
    if (!cfg)
        return 2;
    int32_t max_ch = *(int32_t *)((char *)cfg + 0x14);
    int32_t dev = *(int32_t *)((char *)cfg + 0x0c);
    if (max_ch > 2 && dev != 0x400) {
        char v[92];
        int n = sys_prop_get("debug.mio.dolby.spat", v);
        int spatial_on = n >= 1 && (v[0] == '1' || v[0] == '2' || v[0] == '3');
        if (!spatial_on)
            return 2;
    }
    return max_ch;
}

static __attribute__((noinline, used)) void ddp_body(char *self)
{
    /* 先判断属性和开关：不生效时连状态区都不碰，普通 E-AC3 解码完全不受影响 */
    if (!self || !spat_speaker())
        return;
    uint32_t mode = read_tune();
    if (!mode)
        return;

    char *client = *(char **)(self + 0x158);
    if (!client)
        return;
    struct ddp_ctx *ctx = DDP_CTX_PTR;

    /* 不假设扩展 .bss 一定被清零：magic 不对就整块清掉再启用 */
    if (ctx->magic != CTX_MAGIC) {
        volatile uint32_t *p = (volatile uint32_t *)ctx;
        size_t n = sizeof(struct ddp_ctx) / sizeof(uint32_t);
        while (n--)
            *p++ = 0;
        ctx->magic = CTX_MAGIC;
        log_print(4, TAG, "ctx init");
    }
    if (ctx->tune_mode != mode) {
        ctx->tune_mode = mode;
        ctx->active = 0;
        log_print(4, TAG, "DDP tune: %u", mode);
    }

    int32_t ch = *(int32_t *)(client + 0x4c);
    int32_t ns = *(int32_t *)(client + 0x40);
    int16_t *pcm = *(int16_t **)(client + 0x20);
    if (!pcm || ch < 1 || ch > MAX_CH || ns <= 0 || ns > MAX_SAMP)
        return;
    if (!ctx->active || ctx->last_ch != (uint32_t)ch) {
        reset_filters(ctx);
        ctx->last_ch = (uint32_t)ch;
        ctx->active = 1;
    }
    process_pcm(ctx, pcm, (uint32_t)ns, (uint32_t)ch, mode);
}

#ifdef __aarch64__
/*
 * 挂在 C2SoftDdpDec::process 里 AProcessor::process 调用之后的 cbnz w0 处：
 *   - w0 != 0：原样跳去原错误分支 0x2ad8a4（保持返回码与栈/寄存器不变）；
 *   - w0 == 0：调用 ddp_body(C2SoftDdpDec* = x20)，然后回到 0x2ad478 继续原流程。
 * 进入方式相当于 bl：x30 已经是 0x2ad478，原函数调用本身完全没有被改动。
 */
__attribute__((naked, section(".text.entry"))) void hook_entry(void)
{
    __asm__("cbz w0, 1f\n\t"
            "b orig_error\n\t"        /* 原 cbnz w0, 0x2ad8a4 的错误分支 */
            "1:\n\t"
            "stp x29, x30, [sp, #-0x20]!\n\t"
            "mov x29, sp\n\t"
            "mov x0, x20\n\t"         /* C2SoftDdpDec::this */
            "bl ddp_body\n\t"
            "mov w0, #0\n\t"
            "ldp x29, x30, [sp], #0x20\n\t"
            "ret");                   /* x30 = 0x2ad478 */
}
#endif