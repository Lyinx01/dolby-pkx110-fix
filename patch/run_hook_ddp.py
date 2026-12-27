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
zpath = sys.argv[1] if len(sys.argv) > 1 else max(glob.glob(os.path.join(ROOT, 'dist', '*.zip')), key=os.path.getmtime)
LIB = zipfile.ZipFile(zpath).read(IN_ZIP)
ORIG = zipfile.ZipFile(SRC).read(IN_SRC)
hook = open(os.path.join(HERE, 'out', 'hook_ddp.bin'), 'rb').read()
assert hashlib.sha256(ORIG).hexdigest() == 'a956f10412873a533192c97623a166cdb906a242030cd57ce38d37caaec550a1'
assert LIB[AT:AT + len(hook)] == hook, '库里的代码和编译结果不同'
word = struct.unpack_from('<I', LIB, 0x2ad470)[0]
assert word >> 26 == 0x25 and 0x2ad470 + ((word & 0x3ffffff) << 2) == AT, '调用点没改对'
print('检查', os.path.basename(zpath), '里的 E-AC3 解码器', hashlib.sha256(LIB).hexdigest()[:16])
code = a64sim.load(hook, AT)

CTX = 0x2cc0c0
STR_SPAT = 0x100000
STR_TUNE = 0x100040
STR_NAME_SPAT = 0x100080
STR_NAME_TUNE = 0x1000c0
SELF = 0x200000
CLIENT = 0x201000
PCM = 0x202000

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

def orig_process(s):
    # x20 应为 self；确认第 9 个参数已放到 [sp]
    assert s.x[20] == SELF, hex(s.x[20])
    assert s.mem.get(s.sp, 0) == 1, 'stack arg not copied'
    return 0

logs = []
def log_print(s):
    logs.append(1); return 0

stubs = {0x2be3f0: orig_process, 0x2c0100: prop_get, 0x2be170: log_print}

def run_case(spat, tune, ch, ns, samples, tune_cnt=0, expect_bypass=False, expect_lfe_same=False):
    props['debug.mio.dolby.spat'] = spat.encode()
    props['debug.mio.dolby.ddptune'] = tune.encode()
    s = a64sim.Cpu(code, stubs)
    s.put(0x2c0200, hook)
    s.put(CTX, bytes(0x200))
    s.put(SELF, bytes(0x200))
    s.put(CLIENT, bytes(0x100))
    # ctx fields: tune_mode=0 tune_cnt=tune_cnt active=0 last_ch=0
    s.wr(CTX+4, tune_cnt, 4)
    s.wr(SELF+0x158, CLIENT, 8)
    s.wr(CLIENT+0x20, PCM, 8)
    s.wr(CLIENT+0x4c, ch, 4)
    s.wr(CLIENT+0x40, ns, 4)
    s.put(PCM, samples)
    s.x[20] = SELF
    s.sp = 0x7fff0000
    # 栈参数位放 preSpatializer=1
    s.wr(s.sp, 1, 4)
    s.run(0x2c0200)
    assert s.x[0] == 0, 'return w0'
    out = bytes(s.rd(PCM + i, 1) for i in range(len(samples)))
    mode = s.rd(CTX, 4)
    cnt = s.rd(CTX+4, 4)
    active = s.rd(CTX+8, 4)
    return out, mode, cnt, active, s

import math
N = 480
pcm1 = b''.join(struct.pack('<h', int(10000*math.sin(2*math.pi*60*i/48000))) for i in range(N))
out, mode, cnt, active, s = run_case('0', '2', 1, N, pcm1)
assert out == pcm1 and active == 0, 'spat=0 bypass'
out, mode, cnt, active, s = run_case('2', '2', 1, N, pcm1)
assert out == pcm1 and active == 0, 'spat=2 bypass'
out, mode, cnt, active, s = run_case('3', '0', 1, N, pcm1)
assert out == pcm1 and active == 0, 'tune=0 bypass'
logs.clear()
out, mode, cnt, active, s = run_case('3', '2', 1, N, pcm1)
assert mode == 2 and cnt == 11 and active == 1, (mode, cnt, active)
assert out != pcm1, 'processed'
vals = struct.unpack('<%dh' % N, out)
peak = max(abs(v) for v in vals)
assert peak <= 32767
print('spatial tune=2 ch1: changed, peak', peak, 'logs', len(logs), 'steps', s.steps)

# LFE 满幅应原样保留
N2 = 240
samps = []
for i in range(N2):
    for c in range(6):
        v = 31000 if c == 3 else int(3000*math.sin(2*math.pi*80*i/48000))
        samps.append(struct.pack('<h', v))
pcm6 = b''.join(samps)
out, mode, cnt, active, s = run_case('3', '3', 6, N2, pcm6)
for i in range(N2):
    orig_lfe = struct.unpack_from('<h', pcm6, (i*6+3)*2)[0]
    new_lfe = struct.unpack_from('<h', out, (i*6+3)*2)[0]
    assert orig_lfe == new_lfe, ('LFE changed', i, orig_lfe, new_lfe)
front_changed = any(out[i*12:(i*12+4)] != pcm6[i*12:(i*12+4)] for i in range(N2))
assert front_changed
print('ch6 tune=3: LFE untouched, fronts changed, steps', s.steps)

# 切换档位：12 帧内不重读，第 12 帧后生效并打日志
s = a64sim.Cpu(code, stubs)
s.put(0x2c0200, hook)
s.put(CTX, bytes(0x200)); s.put(SELF, bytes(0x200)); s.put(CLIENT, bytes(0x100))
s.wr(SELF+0x158, CLIENT, 8); s.wr(CLIENT+0x20, PCM, 8); s.wr(CLIENT+0x4c, 1, 4); s.wr(CLIENT+0x40, 1, 4)
s.put(PCM, struct.pack('<h', 1000)); s.x[20] = SELF; s.sp = 0x7fff0000
props['debug.mio.dolby.spat'] = b'3'; props['debug.mio.dolby.ddptune'] = b'2'
s.wr(s.sp, 1, 4)
logs.clear()
def step(s):
    s.x[30] = 0xEEEE
    s.run(0x2c0200)
    return s.rd(CTX, 4), s.rd(CTX+4, 4)
mode, cnt = step(s); assert (mode, cnt) == (2, 11), (mode, cnt)
props['debug.mio.dolby.ddptune'] = b'3'
for _ in range(11):
    s.x[20] = SELF; s.sp = 0x7fff0000; s.wr(s.sp, 1, 4); mode, cnt = step(s)
    assert mode == 2, ('early reload', mode, cnt)
s.x[20] = SELF; s.sp = 0x7fff0000; s.wr(s.sp, 1, 4); mode, cnt = step(s)
assert mode == 3 and len(logs) == 2, (mode, cnt, len(logs))
print('reload after 12 frames: mode', mode, 'logs', len(logs))

# 非法声道/长度/空指针直接跳过
small = struct.pack('<h', 1234)
out, *_ , s = run_case('3', '2', 13, 1, small)
assert out == small
out, *_ , s = run_case('3', '2', 2, 4097, small)
assert out == small
print('a64sim hook_ddp OK')
