"""zeros.py: what share of each matmul's 8-bit activations (shipped arithmetic) are exactly zero."""
import json, sys
import numpy as np
import qref
m = qref.Model(qref.M)
stats = {}
orig = m.mm
def mm(mats, x, sel):
    K = x.shape[1]
    b = x.reshape(x.shape[0], K // 32, 32)
    a = np.abs(b).max(axis=2, keepdims=True)
    q = np.rint(b * np.where(a > 0, 127 / np.where(a > 0, a, 1), 0))
    key = (len(mats), mats[0][1], K)
    z = stats.setdefault(key, [0, 0, 0, 0])
    z[0] += (q == 0).sum(); z[1] += q.size
    z[2] += (np.abs(q) <= 1).sum()
    z[3] += (np.abs(q).max(axis=2) == 0).sum() * 32
    return orig(mats, x, sel)
m.mm = mm
seqs = json.load(open('qref-seqs.json'))[:6]
for n, toks in seqs:
    m.forward(toks, 'U' * len(toks), 'U' * len(toks), n - 1, want_x=True)
for k, (z, t, z1, zb) in stats.items():
    print('matrices %d, N %5d, K %4d: zero %5.2f%%, |q|<=1 %5.2f%%, in all-zero blocks %5.2f%%' % (k[0], k[1], k[2], 100 * z / t, 100 * z1 / t, 100 * zb / t))
