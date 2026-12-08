"""weq.py: relative error power of re-rounded weights, by scheme, for a sample of matrices"""
import sys, numpy as np
sys.argv = [sys.argv[0]]
import qref
f32 = np.float32
m = qref.Model(qref.M)

def fit(A, per_block, iters=12):
    N, K = A.shape
    c = np.ones(K, dtype=np.float64)
    for _ in range(iters):
        S = (A / c).max(axis=1); S[S == 0] = 1
        c = (A / S[:, None]).max(axis=0); c[c == 0] = 1
        if per_block:
            c = np.repeat(c.reshape(-1, 32).max(axis=1), 32)
    S = (A / c).max(axis=1); S[S == 0] = 1
    return S, c

def err(W, S, c):
    step = S[:, None] * c[None, :] / 127
    Wq = np.clip(np.rint(W / step), -127, 127) * step
    return float(((Wq - W) ** 2).sum() / (W ** 2).sum())

def report(name, W):
    W = W.astype(np.float64); A = np.abs(W)
    S1 = A.max(axis=1); S1[S1 == 0] = 1
    out = [err(W, S1, np.ones(W.shape[1]))]
    for pb in (True, False):
        S, c = fit(A, pb)
        out.append(err(W, S, c))
    print("%-22s %5dx%-5d  row %.3e   row+block-col %.3e   row+col %.3e   (Q8_0's own rounding would be ~%.3e)" % (
        (name,) + W.shape + tuple(out) + (float((np.repeat(A.reshape(W.shape[0], -1, 32).max(axis=2), 32, axis=1) ** 2).sum() / 127 ** 2 / 12 / (W ** 2).sum()),)), flush=True)

for l in (0, 1, 6, 13, 20, 27):
    norms, offs = m.layer(l)
    grp = {"qkv": offs[0:3], "o": offs[3:4], "gate|up": offs[4:6], "down": offs[6:7]}
    for g, mats in grp.items():
        W = np.concatenate([m.mat(o, N, K, 0) for o, N, K in mats], axis=0)
        report("layer %d %s" % (l, g), W)
    m.cache.clear()
W = m.mat(m.off_emb, m.vocab, m.dim, 0)[:20000]
report("head (20000 rows)", W)
