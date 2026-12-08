import sys, struct, zlib, pickle
sys.path.insert(0, '.')
import npx, gen
RST, CON07 = 0xfdd20408, 0xfdd2011c
p = npx.Plan(); npx.npu_on(p)
def reset():
    p.write(RST, 0x18001800); p.read(RST); p.write(RST, 0x18000000)
def mm(M, K, N, rep, name, patch=None, **kw):
    reset(); return p.matmul(M, K, N, repeat=rep, name=name, patch=patch, **kw)
# how far a batch goes, and with how many of the buffer's eight banks for the vectors
for M, K, N in ((64, 1024, 3072), (32, 3072, 1024), (32, 2048, 1024), (16, 3072, 1024), (16, 2048, 1024)):
    for con0 in (0x71, 0x62, 0x53, 0x44):
        if con0 != 0x71 and M * K <= 32768: continue
        mm(M, K, N, 5, 'M%d K%d N%d banks %x' % (M, K, N, con0), patch={0x1040: con0})
# many rows in one task
mm(1, 1024, 12288, 5, 'M1 K1024 N12288')
mm(16, 1024, 12288, 5, 'M16 K1024 N12288')
# the clock: 800 MHz (the half divider, by 1.5, of the 1200 MHz PLL) for 600
p.read(CON07); p.write(CON07, 0x01300100); p.read(CON07)
for M in (1, 16, 32):
    mm(M, 1024, 3072, 10, 'M%d K1024 N3072 at 800 MHz' % M)
mm(8, 3072, 1024, 10, 'M8 K3072 N1024 at 800 MHz')
p.write(CON07, 0x01000000); p.read(CON07)
mm(16, 1024, 3072, 10, 'M16 K1024 N3072 at 600 MHz again')
# the NPU running while the cores do the bench: one list that names itself as the next, 4095 times
reset()
k = len(p.script)
c = p.matmul(16, 1024, 12288, name='loop')
run = [i for i in range(k, len(p.script)) if p.script[i][0] == 3][0]
lst = p.script[run][1]
loop = npx.LISTS + p.nlist; p.nlist += 0x400
cm = gen.regcmd(16, 1024, 12288, npx.ABUF, p.bs[(0x3000000, 1024 * 12288)], c)
cm[113] = (0x0101 << 48) | (loop << 16) | 0x10
cm[114] = (0x0101 << 48) | (116 << 16) | 0x14
p.lines += npx.mwq(b''.join(struct.pack('<Q', x) for x in cm), loop)
p.script[k:] = [(10, 0, 0, 0, 0), (8, loop, 116, 0x7fff, 0), (9, 0, 0, 0, 0), (10, 0, 0, 0, 0), (2, 0xfde4003c, 0, 0, 0), (2, 0xfde4002c, 0, 0, 0),
                (1, RST, 0x18001800, 0, 0), (2, RST, 0, 0, 0), (1, RST, 0x18000000, 0, 0), (2, 0xfde4003c, 0, 0, 0),
                (7, npx.SCRIPT, 0, 0, 0)]
p.checks.pop()
open('nb5.plan', 'w').write('\n'.join(p.uboot()) + '\n')
pickle.dump(p.checks, open('nb5.checks', 'wb'))
print(len(p.uboot()), 'lines', len(p.checks), 'tests', 'B end %x' % (npx.BBUF + p.nb), 'C end %x' % (npx.CBUF + p.nc), 'A end %x' % (npx.ABUF + p.na), 'lists end %x' % (npx.LISTS + p.nlist))
