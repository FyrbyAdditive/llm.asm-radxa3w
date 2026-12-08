"""head4.py: two-stage output layer, simpler form: a coarse row is 4-bit codes, but m fixed columns keep all 8 bits."""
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
fn = np.abs(m.fn.astype(np.float64)); fn[fn == 0] = fn[fn > 0].min()
rms = np.sqrt((w.astype(np.float64) ** 2).mean(axis=1))
print("row rms of the int8 weights: median %.1f, 5%% %.1f, 95%% %.1f" % (np.median(rms), np.percentile(rms, 5), np.percentile(rms, 95)))
by_fn = np.argsort(-fn)
by_energy = np.argsort(-(X ** 2).mean(axis=0))
tot = (X ** 2).sum(axis=1)
for mm in (16, 32, 64, 128, 192, 256):
    print("fixed %3d columns hold of the squared norm: chosen by the final norm's gain %.3f, by these states' energy %.3f, each state's own largest %.3f (medians)" % (
        mm, np.median((X[:, by_fn[:mm]] ** 2).sum(axis=1) / tot), np.median((X[:, by_energy[:mm]] ** 2).sum(axis=1) / tot),
        np.median(np.sort(X ** 2, axis=1)[:, ::-1][:, :mm].sum(axis=1) / tot)))
LM = np.array([0.1284, 0.3881, 0.6568, 0.9424, 1.256, 1.618, 2.069, 2.733]); LM = np.concatenate([-LM[::-1], LM])
def lloyd(w, rms):
    best, bn = None, None
    for f in (0.8, 0.9, 1.0, 1.1, 1.25):
        lev = LM[None, :] * (rms * f)[:, None]
        out = np.empty_like(w)
        for i in range(0, w.shape[0], 8192):
            ww = w[i:i + 8192]
            idx = np.abs(ww[:, :, None] - lev[i:i + 8192, None, :].astype(f32)).argmin(axis=2)
            out[i:i + 8192] = np.take_along_axis(lev[i:i + 8192].astype(f32), idx, axis=1)
        n = ((w - out).astype(np.float64) ** 2).sum(axis=1)
        if best is None:
            best, bn = out, n
        else:
            better = n < bn
            best[better] = out[better]; bn[better] = n[better]
    return best
coarse = {"truncated": np.floor((w + 8) / 16).astype(f32) * 16, "16 levels a row": lloyd(w, rms)}
for name, c in coarse.items():
    dl = (w - c).astype(np.float64)
    print("%s: error rms %.2f of weight rms %.1f" % (name, np.sqrt((dl ** 2).mean()), np.sqrt((w.astype(np.float64) ** 2).mean())), flush=True)
    C = qref.gemm(X.astype(f32), c).astype(np.float64)
    for rank_name, rank in (("gain", by_fn), ("energy", by_energy)):
        for mm in (0, 64, 128, 192, 256):
            cols = rank[:mm]
            keep = np.ones(K, bool); keep[cols] = False
            Cc = C + X[:, cols] @ dl[:, cols].T                # those columns exact
            for bname, cw in (("norm", np.ones(K)), ("weighted", fn)):
                n2 = np.sqrt((dl[:, keep] ** 2 * cw[keep] ** 2).sum(axis=1))
                xr = np.sqrt((X[:, keep] ** 2 / cw[keep] ** 2).sum(axis=1))
                E = np.outer(xr, n2)
                cand = (((Cc + E) * S) >= ((Cc - E) * S).max(axis=1, keepdims=True)).sum(axis=1)
                print("  %-15s %3d columns by %-6s exact, bound %-8s: rows left median %6d mean %8.0f p90 %6d max %6d | bytes a row %d" % (
                    name, mm, rank_name, bname, np.median(cand), cand.mean(), np.percentile(cand, 90), cand.max(), (K - mm) // 2 + mm), flush=True)
            if mm == 0 and rank_name == "energy":
                break
