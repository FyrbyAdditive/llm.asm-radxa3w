"""head2.py: could the output layer be done in two exact stages? For real final hidden states (row-scaled
arithmetic), count the rows that a coarse pass with a rigorous bound cannot rule out as the largest logit."""
import json, sys, numpy as np
sys.argv = [sys.argv[0]]
import qref
f32 = np.float32
m = qref.Model(qref.M)
seqs = json.load(open("qref-seqs.json"))[2:10]
xs = []
for n, toks in seqs:
    T = len(toks)
    xs.append(m.forward(toks, 'R' * T, 'R' * T, n - 1, want_x=True))
    print("states", sum(len(x) for x in xs), flush=True)
x = np.concatenate(xs)
np.save("head2-x.npy", x)
m.cache.clear()
# the head, row-scaled: int8 weights and a scale a row
d = m.d; K = m.dim; nb = K // 32; rs = K + 2 * nb
e = np.asarray(d[m.off_emb:m.off_emb + m.vocab * rs]).reshape(m.vocab, rs)
q = e[:, :K].view(np.int8).reshape(m.vocab, nb, 32).astype(f32)
s = np.ascontiguousarray(e[:, K:]).view('<f2').reshape(m.vocab, nb).astype(f32)
S = s.max(axis=1, keepdims=True)
w = np.clip(np.rint(q * np.where(S > 0, s / np.where(S > 0, S, 1), 0)[:, :, None]), -127, 127).reshape(m.vocab, K).astype(f32)
S = S[:, 0].astype(np.float64)
del q, e
fn = np.abs(m.fn.astype(np.float64)); fn[fn == 0] = fn[fn > 0].min()
planes = {}
for bits in (4, 5, 6):
    step = 1 << (8 - bits)
    hi = np.floor((w + step / 2) / step).astype(f32) * step            # the coarse weights, in the same units
    lo = (w - hi).astype(np.float64)
    planes[bits] = (hi, np.sqrt((lo ** 2).sum(axis=1)), np.sqrt((lo ** 2 * fn ** 2).sum(axis=1)), np.abs(lo).max(axis=1))
    print("plane", bits, flush=True)
a = np.abs(x).max(axis=1, keepdims=True)
X = np.clip(np.rint(x * (16256 / a)), -16256, 16256).astype(np.float64)
exact = qref.gemm(X.astype(f32), w).astype(np.float64)      # f32 sums here are near enough for a count
res = {}
for bits, (hi, n2, n2w, nmax) in planes.items():
    C = qref.gemm(X.astype(f32), hi).astype(np.float64)
    for name, E in (("norm", np.outer(np.sqrt((X ** 2).sum(axis=1)), n2)),
                    ("weighted norm", np.outer(np.sqrt((X ** 2 / fn ** 2).sum(axis=1)), n2w)),
                    ("abs sum", np.outer(np.abs(X).sum(axis=1), nmax))):
        lo_b, hi_b = (C - E) * S, (C + E) * S
        cand = (hi_b >= lo_b.max(axis=1, keepdims=True)).sum(axis=1)
        res[(bits, name)] = cand
        print("%d-bit coarse weights, bound by %-13s: rows left: median %6d  mean %8.0f  p90 %6d  max %6d  (of %d)" % (
            bits, name, np.median(cand), cand.mean(), np.percentile(cand, 90), cand.max(), m.vocab), flush=True)
    err = np.abs((exact - C) * S)
    L = exact * S
    top = np.sort(L, axis=1)
    print("   actual error of the coarse logits, in units of the gap between the top logit and the median: median %.4f, largest %.4f"
          % (np.median(err.max(axis=1) / (top[:, -1] - top[:, m.vocab // 2])), (err.max(axis=1) / (top[:, -1] - top[:, m.vocab // 2])).max()), flush=True)
