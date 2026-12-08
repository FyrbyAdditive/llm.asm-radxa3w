import sys, struct, zlib, pickle
sys.path.insert(0, '.')
import npx, gen
RST = 0xfdd20408
p = npx.Plan(); npx.npu_on(p)
p.read(RST)
def reset():
    p.write(RST, 0x18001800); p.read(RST); p.write(RST, 0x18000000); p.read(RST)
for M, K, N, rep in ((2, 64, 32, 1), (3, 64, 32, 1), (4, 64, 32, 1), (8, 64, 32, 1), (2, 128, 64, 1), (3, 128, 64, 1),
                     (1, 1024, 3072, 10), (2, 1024, 3072, 10), (4, 1024, 3072, 10), (8, 1024, 3072, 10), (16, 1024, 3072, 10),
                     (32, 1024, 3072, 10), (4, 3072, 1024, 10), (8, 3072, 1024, 10)):
    reset()
    p.matmul(M, K, N, repeat=rep)
for r in (0xfde4002c, 0xfde4003c): p.read(r)
open('nb3.plan', 'w').write('\n'.join(p.uboot()) + '\n')
pickle.dump(p.checks, open('nb3.checks', 'wb'))
print(len(p.uboot()), 'lines', len(p.checks), 'tests')
