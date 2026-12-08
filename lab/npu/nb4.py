import sys, struct, zlib, pickle
sys.path.insert(0, '.')
import npx, gen
RST = 0xfdd20408
p = npx.Plan(); npx.npu_on(p)
def reset():
    p.write(RST, 0x18001800); p.read(RST); p.write(RST, 0x18000000)
for M, K, N, rep in ((3, 64, 32, 1), (4, 64, 32, 1), (8, 64, 32, 1), (3, 128, 64, 1),
                     (4, 1024, 3072, 10), (8, 1024, 3072, 10), (16, 1024, 3072, 10), (32, 1024, 3072, 10), (8, 3072, 1024, 10)):
    for nm, notch in (('notch N/2-2', N // 2 - 2), ('notch N/2-M', N // 2 - M)):
        reset()
        p.matmul(M, K, N, repeat=rep, patch={0x4038: (notch << 16) | notch}, name='M%d K%d N%d %s' % (M, K, N, nm))
# two tasks from one start: the first list's tail names the second
for amt in (116, 113, 117):
    reset()
    k = len(p.script)
    c1 = p.matmul(1, 64, 32, name='chain %d first' % amt)
    c2 = p.matmul(1, 1024, 1024, name='chain %d second' % amt)
    runs = [i for i in range(k, len(p.script)) if p.script[i][0] == 3]
    l1, l2 = p.script[runs[0]][1], p.script[runs[1]][1]
    # the first list's tail: next list and how much of it
    p.lines.append('mw.q %x %x' % (l1 + 8 * 113, (0x0101 << 48) | (l2 << 16) | 0x10))
    p.lines.append('mw.q %x %x' % (l1 + 8 * 114, (0x0101 << 48) | (amt << 16) | 0x14))
    rest = [e for i, e in enumerate(p.script[k:]) if k + i not in runs]
    p.script[k:] = [(8, l1, 116, 0x7002, 0), (4, 0xfde4003c, 0xfff, 2, 0), (2, 0xfde4002c, 0, 0, 0), (2, 0xfde4003c, 0, 0, 0),
                    (1, 0xfde40024, 0x1ffff, 0, 0)] + rest
for r in (0xfde4002c, 0xfde4003c): p.read(r)
open('nb4.plan', 'w').write('\n'.join(p.uboot()) + '\n')
pickle.dump(p.checks, open('nb4.checks', 'wb'))
print(len(p.uboot()), 'lines', len(p.checks), 'tests')
