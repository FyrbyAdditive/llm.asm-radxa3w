"""head5.py: the two-stage output layer as it would be built: 64 fixed columns (largest final-norm gains) kept at
8 bits, the others as 4-bit codes into sixteen fixed levels times a scale a row; the bound padded for rounding."""
import json, sys, numpy as np
sys.argv = [sys.argv[0]]
import qref
f32 = np.float32
m = qref.Model(qref.M)
seqs = json.load(open("qref-seqs.json"))
try:
    x = np.load("head5-x.npy")
except FileNotFoundError:
    xs = []
    for n, toks in seqs[10:]:
        T = len(toks)
        xs.append(m.forward(toks, 'R' * T, 'R' * T, n - 1, want_x=True))
    x = np.concatenate([np.load("head2-x.npy")] + xs); np.save("head5-x.npy", x)
    m.cache.clear()
print("states", len(x), flush=True)
d = m.d; K = m.dim; nb = K // 32; rs = K + 2 * nb
e = np.asarray(d[m.off_emb:m.off_emb + m.vocab * rs]).reshape(m.vocab, rs)
q = e[:, :K].view(np.int8).reshape(m.vocab, nb, 32).astype(f32)
s = np.ascontiguousarray(e[:, K:]).view('<f2').reshape(m.vocab, nb).astype(f32)
S = s.max(axis=1, keepdims=True)
w = np.clip(np.rint(q * np.where(S > 0, s / np.where(S > 0, S, 1), 0)[:, :, None]), -127, 127).reshape(m.vocab, K).astype(f32)
S = S[:, 0].astype(np.float64)
del q, e
a = np.abs(x).max(axis=1, keepdims=True)
X = np.clip(np.rint(x * (16256 / a)), -16256, 16256).astype(np.float64)
fn = np.abs(m.fn.astype(np.float64))
T8 = np.array([5, 16, 26, 38, 50, 65, 83, 109], dtype=np.float64); TAB = np.concatenate([-T8[::-1], T8])
rms = np.sqrt((w.astype(np.float64) ** 2).mean(axis=1))
wn = np.sqrt((w.astype(np.float64) ** 2).sum(axis=1))
exact = None
for ncol in (32, 64, 96):
    cols = np.argsort(-fn, kind="stable")[:ncol]
    keep = np.ones(K, bool); keep[cols] = False
    for f in (0.9, 1.0, 1.1):
        t = rms * f / 40
        t[t == 0] = 1
        c = np.empty_like(w)
        for i in range(0, m.vocab, 8192):
            lev = (TAB[None, :] * t[i:i + 8192, None]).astype(f32)
            idx = np.abs(w[i:i + 8192, :, None] - lev[:, None, :]).argmin(axis=2)
            c[i:i + 8192] = np.take_along_axis(lev, idx, axis=1)
        c[:, cols] = w[:, cols]
        dl = (w - c).astype(np.float64)
        er = np.sqrt((dl ** 2).sum(axis=1))
        C = qref.gemm(X.astype(f32), c).astype(np.float64)
        rho = np.sqrt((X[:, keep] ** 2).sum(axis=1)); xn = np.sqrt((X ** 2).sum(axis=1))
        al = 2.0 ** -9
        E = np.outer(rho + al * xn, er + al * wn)
        Lb = ((C - E) * S).max(axis=1, keepdims=True)
        cand = (((C + E) * S) >= Lb).sum(axis=1)
        if exact is None:
            exact = qref.gemm(X.astype(f32), w).astype(np.float64)
        miss = int((np.take_along_axis((C + E) * S, (exact * S).argmax(axis=1)[:, None], axis=1) < Lb).sum())
        print("%3d columns, scale %.1f rms/40: error rms %.2f; rows left median %5d mean %7.0f p90 %6d p99 %6d max %6d; MB a token %.1f; best row missed %d times" % (
            ncol, f, np.sqrt((dl[:, keep] ** 2).mean()), np.median(cand), cand.mean(), np.percentile(cand, 90), np.percentile(cand, 99), cand.max(),
            (m.vocab * ((K - ncol) / 2 + ncol + 12) + cand.mean() * 1024) / 1e6, miss), flush=True)
