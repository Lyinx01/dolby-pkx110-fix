# 把成品里补好的 E-AC3 解码器库那段机器指令一条条执行，检查“外放空间音频补偿”补丁。不连手机。
# 用法：python run_hook_ddp.py [压缩包]   不给就用 dist 里最新的压缩包
import glob, hashlib, math, os, struct, sys, zipfile
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import a64sim

ROOT = os.path.dirname(HERE)
SRC = os.path.join(ROOT, '一加13官方c17103杜比全景+解码器_KSU_1.zip')
IN_SRC = 'system/system_ext/lib64/dolbyaidl/libcodec2_soft_ddpdec_dolby.so'
IN_ZIP = 'system/system_ext/lib64/libcodec2_soft_ddpdec_dolby.so'
AT = 0x2c0200
CHAN_AT = 0x2c0c00
CHAN_SLOT = 0x2c8a28
ERR = 0x2ad8a4
MAGIC = 0x44445031
# 主循环前瞻/限幅环形缓冲延迟 LIM_D-1 = 23 个样本（约 0.48 ms）
LAG = 23
# 真机上库被 mmap 到高地址（tombstone 实测 base = PC 0x75f015d2b4 - 0x2c02b4）；
# 仿真必须带非零 load_bias，否则会漏掉“整数常量绝对寻址 0x2cc0c0”这类在真机必崩的 bug。
BIAS = 0x75f0131000
zpath = sys.argv[1] if len(sys.argv) > 1 else max(glob.glob(os.path.join(ROOT, 'dist', '*.zip')), key=os.path.getmtime)
LIB = zipfile.ZipFile(zpath).read(IN_ZIP)
ORIG = zipfile.ZipFile(SRC).read(IN_SRC)
hook = open(os.path.join(HERE, 'out', 'hook_ddp.bin'), 'rb').read()
hook_chan = open(os.path.join(HERE, 'out', 'hook_ddp_chan.bin'), 'rb').read()
assert hashlib.sha256(ORIG).hexdigest() == 'a956f10412873a533192c97623a166cdb906a242030cd57ce38d37caaec550a1'
assert LIB[AT:AT + len(hook)] == hook, '库里的代码和编译结果不同'
assert LIB[CHAN_AT:CHAN_AT + len(hook_chan)] == hook_chan, '库里的声道门限代码和编译结果不同'
assert struct.unpack_from('<I', ORIG, 0x2ad474)[0] == 0x35002180, '原库 0x2ad474 不是 cbnz w0, 0x2ad8a4'
word = struct.unpack_from('<I', LIB, 0x2ad474)[0]
assert word >> 26 == 0x25 and 0x2ad474 + ((word & 0x3ffffff) << 2) == AT, '调用点后 cbnz 没改成 bl hook'
print('检查', os.path.basename(zpath), '里的 E-AC3 解码器', hashlib.sha256(LIB).hexdigest()[:16])
code = a64sim.load(hook, AT + BIAS)

CTX = 0x2cc0c0 + BIAS
SELF = 0x200000 + BIAS
CLIENT = 0x201000 + BIAS
PCM = 0x202000 + BIAS

props = {'debug.mio.dolby.spat': b'3', 'debug.mio.dolby.ddptune': b'2'}

def cstr_read(s, a):
    out = bytearray()
    while s.mem.get(a, 0):
        out.append(s.mem[a]); a += 1
    return out.decode('latin1')

def prop_get(s):
    name = cstr_read(s, s.x[0])
    buf = s.x[1]
    val = props.get(name, b'')
    s.put(buf, val + b'\0')
    return len(val)

logs = []
def log_print(s):
    logs.append(1); return 0

err_seen = []
def orig_error(s):
    # 错误分支应原样拿到 w0 和未改动的栈
    err_seen.append((s.x[0] & 0xffffffff, s.sp))
    return 0

stubs = {0x2c0100 + BIAS: prop_get, 0x2be170 + BIAS: log_print, ERR + BIAS: orig_error}

def ctx_dirty():
    return bytes([0xA5]) * 0x200

def run_case(spat, tune, ch, ns, samples, w0=0, dirty=True):
    props['debug.mio.dolby.spat'] = spat.encode()
    props['debug.mio.dolby.ddptune'] = tune.encode()
    s = a64sim.Cpu(code, stubs)
    s.put(AT + BIAS, hook)
    s.put(CTX, ctx_dirty() if dirty else bytes(0x200))
    s.put(SELF, bytes(0x200))
    s.put(CLIENT, bytes(0x100))
    s.wr(SELF+0x158, CLIENT, 8)
    s.wr(CLIENT+0x20, PCM, 8)
    s.wr(CLIENT+0x4c, ch, 4)
    s.wr(CLIENT+0x40, ns, 4)
    s.put(PCM, samples)
    s.x[0] = w0
    s.x[20] = SELF
    s.sp = 0x7fff0000
    err_seen.clear(); logs.clear()
    s.run(AT + BIAS)
    out = bytes(s.rd(PCM + i, 1) for i in range(len(samples)))
    magic = s.rd(CTX, 4)
    mode = s.rd(CTX+4, 4)
    active = s.rd(CTX+8, 4)
    ctx = bytes(s.rd(CTX + i, 1) for i in range(0x200))
    return out, magic, mode, active, ctx, s

N = 480
pcm1 = b''.join(struct.pack('<h', int(10000*math.sin(2*math.pi*60*i/48000))) for i in range(N))

# 不生效的路径：连状态区都不能碰（状态区故意填满 0xA5）
for spat, tune, label in (('0', '2', 'spat=0'), ('2', '2', 'spat=2'), ('3', '0', 'tune=0'), ('3', '9', 'tune=9')):
    out, magic, mode, active, ctx, s = run_case(spat, tune, 1, N, pcm1)
    assert out == pcm1, label + ' bypass'
    assert ctx == ctx_dirty(), label + ' 不应读写状态区'

# 错误返回码：直接跳去 0x2ad8a4，不碰状态区/PCM，w0 原样
out, magic, mode, active, ctx, s = run_case('3', '2', 1, N, pcm1, w0=0x55)
assert out == pcm1 and ctx == ctx_dirty(), 'error path must not touch audio/ctx'
assert err_seen == [(0x55, 0x7fff0000)], err_seen

# 状态区是垃圾（模拟扩展 .bss 未清零）：magic 校验后自动初始化并处理
logs.clear()
out, magic, mode, active, ctx, s = run_case('3', '2', 1, N, pcm1)
assert magic == MAGIC and mode == 2 and active == 1, (hex(magic), mode, active)
assert len(logs) >= 2, ('logs', len(logs))
assert out != pcm1, 'processed'
vals = struct.unpack('<%dh' % N, out)
peak = max(abs(v) for v in vals)
assert peak <= 25000, peak
print('spatial tune=2 ch1: changed, peak', peak, 'logs', len(logs), 'steps', s.steps)

# LFE 不做 EQ，但和主声道一样吃 -4 dB 回调并进入限幅（避免下混时相对主声道高 4 dB 顶爆）
N2 = 240
samps = []
for i in range(N2):
    for c in range(6):
        v = (12000 if (i & 1) else -12000) if c == 3 else int(1000*math.sin(2*math.pi*80*i/48000))
        samps.append(struct.pack('<h', v))
pcm6 = b''.join(samps)
out, magic, mode, active, ctx, s = run_case('3', '3', 6, N2, pcm6)
assert magic == MAGIC
for i in range(N2):
    new_lfe = struct.unpack_from('<h', out, (i*6+3)*2)[0]
    if i < LAG:
        assert new_lfe == 0, ('LFE initial delay should be silent', i, new_lfe)
    else:
        orig_lfe = struct.unpack_from('<h', pcm6, ((i-LAG)*6+3)*2)[0]
        exp = (orig_lfe * 2584 + 2048) >> 12
        assert new_lfe == exp, ('LFE should be trimmed but not EQd', i, orig_lfe, new_lfe, exp)
front_changed = any(out[i*12:(i*12+4)] != pcm6[(i-LAG)*12:(i-LAG)*12+4] for i in range(LAG, N2))
assert front_changed
print('ch6 tune=3: LFE trim/no-EQ, fronts changed, steps', s.steps)

# 5.1 同相大信号：机器码路径也验证左右下混合成峰值被压到 0.75FS 附近
N3 = 240
samps = []
for i in range(N3):
    v = int(20000*math.sin(2*math.pi*120*i/48000))
    for c in range(6):
        samps.append(struct.pack('<h', v))
pcm5 = b''.join(samps)
out, magic, mode, active, ctx, s = run_case('3', '2', 6, N3, pcm5)
vals = [struct.unpack_from('<h', out, i*2)[0] for i in range(N3*6)]
p6 = 0; dpeak = 0.0
for i in range(LAG, N3):
    v = vals[i*6:(i+1)*6]
    p6 = max(p6, max(abs(x) for x in v))
    dl = v[0] + 0.70710678*v[2] + 0.70710678*v[4] + v[3]
    dr = v[1] + 0.70710678*v[2] + 0.70710678*v[5] + v[3]
    dpeak = max(dpeak, abs(dl), abs(dr))
assert p6 <= 25000, p6
assert dpeak <= 25200.0, dpeak
print('ch6 loud downmix: per-ch', p6, 'L/R', round(dpeak), 'steps', s.steps)

# 切档立即生效并打日志；非法档位按 0 处理（不碰状态区）
s = a64sim.Cpu(code, stubs)
s.put(AT + BIAS, hook); s.put(CTX, bytes(0x200)); s.put(SELF, bytes(0x200)); s.put(CLIENT, bytes(0x100))
s.wr(SELF+0x158, CLIENT, 8); s.wr(CLIENT+0x20, PCM, 8); s.wr(CLIENT+0x4c, 1, 4); s.wr(CLIENT+0x40, 1, 4)
s.put(PCM, struct.pack('<h', 1000))
props['debug.mio.dolby.spat'] = b'3'; props['debug.mio.dolby.ddptune'] = b'2'
def step(s, w0):
    s.x[0] = w0; s.x[20] = SELF; s.sp = 0x7fff0000
    s.run(AT + BIAS)
    return s.rd(CTX, 4), s.rd(CTX+4, 4), s.rd(CTX+8, 4)
logs.clear()
mode0, mode, active = step(s, 0); assert (mode0, mode, active) == (MAGIC, 2, 1), (hex(mode0), mode, active)
logs.clear()
props['debug.mio.dolby.ddptune'] = b'3'
mode0, mode, active = step(s, 0)
assert mode == 3 and active == 1 and len(logs) == 1, (mode, active, len(logs))
props['debug.mio.dolby.ddptune'] = b'9'
before = bytes(s.rd(CTX + i, 1) for i in range(0x200))
mode0, mode, active = step(s, 0)
after = bytes(s.rd(CTX + i, 1) for i in range(0x200))
assert before == after, 'invalid tune must not touch ctx'
print('instant tune switch: mode', mode, 'logs', len(logs))

# 非法声道/长度/空指针直接跳过
small = struct.pack('<h', 1234)
out, *_ , s = run_case('3', '2', 13, 1, small)
assert out == small
out, *_ , s = run_case('3', '2', 2, 4097, small)
assert out == small
# 1.3.15：DdpDynamicConfig 的最大输出声道虚表槽被改成 0x2c0c00 的“空间音频未开就限 2 声道”入口
assert struct.unpack_from('<Q', LIB, CHAN_SLOT)[0] == CHAN_AT, 'vtable 最大输出声道槽没改到 ddp_chan_limit'
CFG = 0x203000 + BIAS
code_chan = a64sim.load(hook_chan, CHAN_AT + BIAS)
def run_chan(spat, dev, mx):
    props['debug.mio.dolby.spat'] = spat.encode()
    s = a64sim.Cpu(code_chan, stubs)
    s.put(AT + BIAS, hook)            # 字符串常量仍放在主 hook 的 rodata 里
    s.put(CHAN_AT + BIAS, hook_chan)
    s.put(CFG, bytes(0x20))
    s.wr(CFG + 0xc, dev, 4)
    s.wr(CFG + 0x14, mx, 4)
    s.x[0] = CFG; s.x[30] = 0; s.sp = 0x7fff0000
    s.run(CHAN_AT + BIAS)
    return s.x[0] & 0xffffffff
assert run_chan('0', 0x80, 12) == 2, 'spat=0 必须把 12 声道压成 2 声道'
assert run_chan('0', 0x80, 6) == 2, 'spat=0 5.1 也压成 2 声道'
assert run_chan('0', 0x80, 2) == 2
for sp in ('1', '2', '3'):
    assert run_chan(sp, 0x80, 12) == 12, ('spat=' + sp + ' 保持多声道')
assert run_chan('', 0x80, 12) == 2, '属性缺失按空间音频未开处理'
assert run_chan('0', 0x400, 12) == 12, 'HDMI 不受门限影响'
print('a64sim hook_ddp OK (load_bias 0x%x)' % BIAS)