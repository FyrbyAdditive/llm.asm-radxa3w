"""head3.py: two-stage output layer with 4-bit coarse weights, the largest activations' columns done exactly."""
import sys, numpy as np
sys.argv = [sys.argv[0]]
import qref
f32 = np.float32
m = qref.Model(qref.M)
x = np.load("head2-x.npy")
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
e2 = np.sort(X ** 2, axis=1)[:, ::-1].cumsum(axis=1) / (X ** 2).sum(axis=1, keepdims=True)
for mm in (1, 2, 4, 8, 16, 32, 64, 128, 256):
    print("largest %3d of 1024 activations hold %.3f of the squared norm (median over %d states; least %.3f)" % (mm, np.median(e2[:, mm - 1]), len(X), e2[:, mm - 1].min()))
hi = np.floor((w + 8) / 16).astype(f32) * 16
lo = (w - hi)
n2 = np.sqrt((lo.astype(np.float64) ** 2).sum(axis=1))
C = qref.gemm(X.astype(f32), hi).astype(np.float64)
order = np.argsort(-np.abs(X), axis=1)
for mm in (0, 8, 16, 32, 64, 128):
    cand = []
    for t in range(len(X)):
        cols = order[t, :mm]
        c = C[t] + lo[:, cols].astype(np.float64) @ X[t, cols]
        rest = np.sqrt(max((X[t] ** 2).sum() - (X[t, cols] ** 2).sum(), 0))
        lo_b, hi_b = (c - n2 * rest) * S, (c + n2 * rest) * S
        cand.append(int((hi_b >= lo_b.max()).sum()))
    cand = np.array(cand)
    print("4-bit coarse, %3d columns exact: rows left: median %6d  mean %8.0f  p90 %6d  max %6d" % (mm, np.median(cand), cand.mean(), np.percentile(cand, 90), cand.max()), flush=True)
