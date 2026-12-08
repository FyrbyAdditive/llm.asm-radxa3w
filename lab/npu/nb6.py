import sys, struct, zlib, pickle
sys.path.insert(0, '.')
import npx, gen
RST = 0xfdd20408
npx.BBUF = 0x40000000                   # more weights than fit below the device tree
p = npx.Plan(); npx.npu_on(p)
def reset():
    p.write(RST, 0x18001800); p.read(RST); p.write(RST, 0x18000000)
def banks(M, K):
    d = -(-M * K // 32768)
    return ((8 - d) << 4) | d
def mm(M, K, N, rep, name=None):
    reset(); return p.matmul(M, K, N, repeat=rep, name=name, patch={0x1040: banks(M, K)})
# how many rows one task takes
for M, K, N in ((1, 1024, 4096), (16, 1024, 4096), (1, 1024, 6144), (16, 1024, 6144), (16, 1024, 8192), (2, 3072, 3072), (16, 2048, 3072)):
    mm(M, K, N, 5)
def loop(M, K, N):
    """a list for this shape that names itself as the next"""
    k = len(p.script)
    a = npx.ABUF + p.na
    c = p.matmul(M, K, N, name='loop')
    p.checks.pop()
    cm = gen.regcmd(M, K, N, a, p.bs[(0x3000000, K * N)], c)
    cm = [((w & 0xffff00000000ffff) | (banks(M, K) << 16)) if (w & 0xffff) == 0x1040 and (w >> 48) else w for w in cm]
    cm[113] = (0x0101 << 48) | ((npx.LISTS + p.nlist) << 16) | 0x10
    cm[114] = (0x0101 << 48) | (116 << 16) | 0x14
    lst = npx.LISTS + p.nlist; p.nlist += 0x400
    p.lines += npx.mwq(b''.join(struct.pack('<Q', x) for x in cm), lst)
    del p.script[k:]
    return lst
la = loop(2, 3072, 3072)        # all weight reading, as a decoded token is
lb = loop(16, 1024, 3072)       # a prompt batch
reset()
SCR = npx.SCRIPT + 8
i8 = len(p.script) + 1          # the entry that starts the loop
p.script += [(10, 0, 0, 0, 0), (8, la, 116, 0x7fff, 0), (9, 0, 0, 0, 0), (10, 0, 0, 0, 0), (2, 0xfde4003c, 0, 0, 0), (2, 0xfde4002c, 0, 0, 0),
             (1, RST, 0x18001800, 0, 0), (2, RST, 0, 0, 0), (1, RST, 0x18000000, 0, 0), (2, 0xfde4003c, 0, 0, 0)]
iend = len(p.script) + 2        # the entry that takes the script away: the first time round it writes elsewhere
p.script += [(7, SCR + 40 * i8 + 8, lb, 0, 0), (7, SCR + 40 * iend + 8, npx.SCRIPT, 0, 0), (7, npx.SCRIPT + 0x70000, 0, 0, 0)]
open('nb6.plan', 'w').write('\n'.join(p.uboot()) + '\n')
pickle.dump(p.checks, open('nb6.checks', 'wb'))
print(len(p.uboot()), 'lines', len(p.checks), 'tests', 'B end %x' % (npx.BBUF + p.nb), 'C end %x' % (npx.CBUF + p.nc), 'A end %x' % (npx.ABUF + p.na), 'lists end %x' % (npx.LISTS + p.nlist), 'script', len(p.script))
