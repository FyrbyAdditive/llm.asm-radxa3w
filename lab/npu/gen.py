"""gen.py -- the NPU's register list for C(M,N) = A(M,K) x B(K,N), int8 -> int32,
after the lists Rockchip's library submitted (tests/logs/2026-12-07-linux-npu.log)."""
import pickle
RUNS = pickle.load(open(__file__.rsplit('/', 1)[0] + '/runs.pkl', 'rb'))
BASE = RUNS[1]['cmds'][1]                     # M=1 K=64 N=32, native layout


def regcmd(M, K, N, a, b, c, base=BASE):
    v = {}
    v[0x1024] = ((K - 1) << 16) | K
    v[0x1030] = K * N
    v[0x1034] = K
    v[0x1038] = 0x01010000 | N
    v[0x1044] = 0x10000 | (K // 32)
    v[0x1070] = a
    v[0x1110] = b
    v[0x4020] = c
    v[0x3014] = N - 1
    v[0x403c] = ((N - 1) << 16) | (N - 1)
    if M == 1:
        v[0x1084] = ((K // 8) << 16) | 1
        v[0x400c] = 0x02000108 | (N << 8)
    else:                                     # after the one M = 2 trace and the runs of 8 Dec: A and C plain
        v[0x1010] = M << 4                    # (M, K) and (M, N); a vector is a line of K/8 atoms, surfaces
        v[0x1020] = 0x10000 | M               # one atom apart; C's lines are N/2 atoms, of which a surface
        v[0x102c] = M                         # writes two
        v[0x107c] = K // 8
        v[0x1080] = 1
        v[0x1084] = 0x10000 | M
        v[0x1088] = K
        v[0x3010] = (M - 1) << 16             # read as a count of lines less one: 0x10000 for M = 2
        v[0x400c] = 0x108
        v[0x4034] = M - 1
        v[0x4038] = ((N // 2 - 2) << 16) | (N // 2 - 2)
    out = []
    for w in base[:113]:
        reg = w & 0xffff
        if reg in v and (w >> 48) != 0:
            w = (w & 0xffff00000000ffff) | (v[reg] << 16)
        out.append(w)
    return out + list(base[113:121])


if __name__ == '__main__':
    for r in RUNS:
        M, K, N = [int(x) for x in r['shape'].split()[:3]]
        t = r['cmds'][1]
        get = lambda reg: [(w >> 16) & 0xffffffff for w in t[:113] if w & 0xffff == reg][0]
        g = regcmd(M, K, N, get(0x1070), get(0x1110), get(0x4020))
        bad = [(i, '%016x' % x, '%016x' % y) for i, (x, y) in enumerate(zip(g, t)) if x != y]
        print(r['shape'], 'same as the trace' if not bad and len(g) == len(t) else bad)
