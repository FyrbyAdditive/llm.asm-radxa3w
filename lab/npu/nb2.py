import sys, struct, zlib, pickle
sys.path.insert(0, '.')
import npx, gen
K, N = 64, 32
A_OFF, B_OFF = 0x2000000, 0x3000000
lines, script, checks = [], [], []
e = lambda *a: script.append(tuple(list(a) + [0] * (5 - len(a))))
p = npx.Plan(); npx.npu_on(p); script += p.script
B = npx.BBUF
lines.append('cp.b %x %x %x' % (npx.MODEL_RAM + B_OFF, B, K * N))
ci = 0
for mi, M in enumerate((2, 3, 4)):
    a = npx.ABUF + mi * 0x1000
    lst = npx.LISTS + mi * 0x400
    lines.append('cp.b %x %x %x' % (npx.MODEL_RAM + A_OFF, a, M * K))
    cmds = gen.regcmd(M, K, N, a, B, npx.CBUF)
    lines += npx.mwq(b''.join(struct.pack('<Q', x) for x in cmds), lst)
    idx = {w & 0xffff: i for i, w in enumerate(cmds[:113]) if w >> 48}
    want = npx.expect(M, K, N, A_OFF, B_OFF)
    combos = [(8, 1, 14)] if M == 2 else [(ls, ss, nt) for ls in (8, 4 * M) for ss in (1, M - 1) for nt in (16 - M, 8 * M - 2, 7 * M, 14)]
    for ls, ss, nt in combos:
        c = npx.CBUF + ci * 0x1000; ci += 1
        lines.append('mw.l %x deadbeef %x' % (c, M * N + 8))
        for reg, v in ((0x107c, ls), (0x1080, ss), (0x3010, 0x10000), (0x4038, (nt << 16) | nt), (0x4020, c)):
            i = idx[reg]
            e(7, lst + 8 * i, (cmds[i] & 0xffff00000000ffff) | (v << 16))
        e(3, lst, 113 + 4 - 1, 0x7001, 1)
        e(5, c, 4 * M * N)
        checks.append(('M%d line %d surf %d notch %d' % (M, ls, ss, nt), c, zlib.crc32(want)))
    e(6, c, M * N)                                   # the last variant's output, whole
    open('nb2-want-M%d.txt' % M, 'w').write(' '.join('%08x' % x for x in struct.unpack('<%dI' % (M * N), want)))
s = b'NPULAB01' + b''.join(struct.pack('<5Q', *x) for x in script) + struct.pack('<5Q', 0, 0, 0, 0, 0)
lines += npx.mwq(s, npx.SCRIPT)
open('nb2.plan', 'w').write('\n'.join(lines) + '\n')
pickle.dump(checks, open('nb2.checks', 'wb'))
print(len(lines), 'lines', len(checks), 'variants')
