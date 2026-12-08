import sys, struct, zlib, pickle
import numpy as np
sys.path.insert(0, '.')
import npx, gen
RST = 0xfdd20408
npx.BBUF = 0x40000000
p = npx.Plan(); npx.npu_on(p)
def reset():
    p.write(RST, 0x18001800); p.read(RST); p.write(RST, 0x18000000)
def banks(M, K):
    d = -(-M * K // 32768)
    return ((8 - d) << 4) | d
def mm(M, K, N, rep, name=None, patch=None):
    reset()
    pt = {0x1040: banks(M, K)}; pt.update(patch or {})
    return p.matmul(M, K, N, repeat=rep, name=name, patch=pt)
# the weight and data burst lengths (0x1078 as traced: 0x171c07)
for v in (0x171c07, 0x1f1c0f, 0x1f1c07, 0x171c0f, 0x131c03):
    mm(1, 1024, 3072, 10, 'M1 K1024 N3072 dma %x' % v, {0x1078: v})
mm(16, 1024, 3072, 10, 'M16 K1024 N3072 dma 1f1c0f', {0x1078: 0x1f1c0f})
# vectors 4096 bytes apart, as the lab engine keeps its digit planes
def strided(M, K, N, stride, bank_bytes):
    reset()
    k = len(p.script); nchk = len(p.checks)
    a_off = 0x2000000
    a = npx.ABUF + p.na
    c = p.matmul(M, K, N, repeat=5, name='M%d K%d N%d lines %d apart' % (M, K, N, stride),
                 patch={0x1040: banks(1, bank_bytes), 0x107c: stride // 8})
    p.na += (M * stride + 4095) & ~4095
    p.lines.append('cp.b %x %x %x' % (npx.MODEL_RAM + a_off, a, M * stride))
    d = npx.model()
    A = np.stack([np.asarray(d[a_off + m * stride: a_off + m * stride + K]) for m in range(M)]).astype(np.int64)
    w = np.asarray(d[0x3000000:0x3000000 + K * N])[npx.b_index(K, N)].astype(np.int64)
    want = (A @ w.T).astype('<i4').tobytes()
    nm, cc, n, _, _ = p.checks[nchk]
    p.checks[nchk] = (nm, cc, n, zlib.crc32(want), '')
strided(16, 1024, 3072, 4096, 16 * 1024)
strided(16, 1024, 3072, 4096, 16 * 4096)
strided(16, 3072, 1024, 4096, 16 * 3072)
strided(16, 3072, 1024, 4096, 16 * 4096)
# the bench with the NPU running prompt-batch tasks beside it, then with one-vector tasks
def loop(M, K, N):
    k = len(p.script)
    a = npx.ABUF + p.na
    c = p.matmul(M, K, N, name='loop')
    p.checks.pop()
    cm = gen.regcmd(M, K, N, a, p.bs[(0x3000000, K * N)], c)
    cm = [((w & 0xffff00000000ffff) | (banks(M, K) << 16)) if (w & 0xffff) == 0x1040 and (w >> 48) else w for w in cm]
    lst = npx.LISTS + p.nlist; p.nlist += 0x400
    cm[113] = (0x0101 << 48) | (lst << 16) | 0x10
    cm[114] = (0x0101 << 48) | (116 << 16) | 0x14
    p.lines += npx.mwq(b''.join(struct.pack('<Q', x) for x in cm), lst)
    del p.script[k:]
    return lst
la = loop(16, 1024, 6144)       # a prompt batch's largest matmul: 1.7 ms a task, 7 s in all
lb = loop(2, 3072, 3072)
reset()
SCR = npx.SCRIPT + 8
i8 = len(p.script) + 1
p.script += [(10, 0, 0, 0, 0), (8, la, 116, 0x7fff, 0), (9, 0, 0, 0, 0), (10, 0, 0, 0, 0), (2, 0xfde4003c, 0, 0, 0), (2, 0xfde4002c, 0, 0, 0),
             (1, RST, 0x18001800, 0, 0), (2, RST, 0, 0, 0), (1, RST, 0x18000000, 0, 0), (2, 0xfde4003c, 0, 0, 0)]
iend = len(p.script)            # this entry takes the script away, the second time round
p.script += [(7, npx.SCRIPT + 0x70000, 0, 0, 0), (7, SCR + 40 * i8 + 8, lb, 0, 0), (7, SCR + 40 * iend + 8, npx.SCRIPT, 0, 0)]
open('nb7.plan', 'w').write('\n'.join(p.uboot()) + '\n')
pickle.dump(p.checks, open('nb7.checks', 'wb'))
print(len(p.uboot()), 'lines', len(p.checks), 'tests', 'B end %x' % (npx.BBUF + p.nb), 'C end %x' % (npx.CBUF + p.nc), 'A end %x' % (npx.ABUF + p.na), 'lists end %x' % (npx.LISTS + p.nlist), 'script', len(p.script))
