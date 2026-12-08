#!/usr/bin/env python3
"""qref.py: how far each activation/weight arithmetic moves the model's next-token distribution from the
same Q8_0 weights with float activations. A numpy model of the forward pass, teacher-forced on token
sequences (qref-seqs.json: [[n_prompt, [tokens...]], ...]).

Arithmetics, per matmul (a matmul is linear, so quantised operands can be multiplied as floats):
  F  weights as filed (int8 x block scale), activations float                    -- the reference
  U  weights as filed, activations 8 bits with a scale per 32 values             -- shipped (upstream's)
  R  weights re-rounded to one scale per row, activations 15 bits, one scale     -- row-scaled
  W  weights re-rounded, activations float                                       -- R's weight part alone
  X  weights as filed, activations 15 bits                                       -- R's activation part alone
  S  weights rounded to 7 bits within their blocks, activations float            -- a yardstick
  H  prompt positions R, reply positions U, output layer U                       -- row-scaled prefill only
"""
import json, struct, sys, time
import numpy as np
from multiprocessing.pool import ThreadPool

f32 = np.float32
M = "/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin"
a64 = lambda n: (n + 63) & ~63


def x8(x):
    T, K = x.shape
    b = x.reshape(T, K // 32, 32)
    a = np.abs(b).max(axis=2, keepdims=True)
    inv = np.where(a > 0, f32(127) / np.where(a > 0, a, 1), 0).astype(f32)
    return (np.rint(b * inv) * (a / f32(127))).reshape(T, K).astype(f32)


def x15(x):
    a = np.abs(x).max(axis=1, keepdims=True)
    inv = np.where(a > 0, f32(16256) / np.where(a > 0, a, 1), 0).astype(f32)
    return (np.clip(np.rint(x * inv), -16256, 16256) * (a / f32(16256))).astype(f32)


POOL = ThreadPool(20)


def gemm(x, W):
    """x @ W.T on every core (this numpy's BLAS has one thread)"""
    n = max(1, min(20, W.shape[0] // 64))
    cuts = [W.shape[0] * i // n for i in range(n + 1)]
    return np.concatenate(POOL.map(lambda i: x @ W[cuts[i]:cuts[i + 1]].T, range(n)), axis=1)


XF = {'S': None, 'F': None, 'U': x8, 'R': x15, 'W': None, 'X': x15}
WV = {'S': 2, 'F': 0, 'U': 0, 'R': 1, 'W': 1, 'X': 0}


class Model:
    def __init__(self, path):
        d = self.d = np.memmap(path, dtype=np.uint8, mode='r')
        h = d[:128].tobytes()
        (self.dim, self.hidden, self.L, self.nh, self.nkv, self.hd, self.vocab, _) = struct.unpack_from('<8I', h, 8)
        self.eps, self.theta = struct.unpack_from('<2f', h, 40)
        self.off_emb, self.off_layers, self.stride, self.off_fn = struct.unpack_from('<4Q', h, 72)
        self.cache = {}
        self.fn = np.frombuffer(d[self.off_fn:self.off_fn + 4 * self.dim].tobytes(), dtype='<f4')

    def mat(self, off, N, K, variant):
        key = (off, variant)
        if key not in self.cache:
            nb = K // 32
            m = np.asarray(self.d[off:off + N * (K + 2 * nb)]).reshape(N, K + 2 * nb)
            q = m[:, :K].view(np.int8).reshape(N, nb, 32).astype(f32)
            s = np.ascontiguousarray(m[:, K:]).view('<f2').reshape(N, nb).astype(f32)
            if variant == 2:                                    # seven bits a weight, the block scales kept
                q = 2 * np.rint(q / 2)
            elif variant:
                S = s.max(axis=1, keepdims=True)
                r = np.where(S > 0, s / np.where(S > 0, S, 1), 0)
                q = np.clip(np.rint(q * r[:, :, None]), -127, 127)
                s = np.broadcast_to(S, s.shape)
            self.cache[key] = (q * s[:, :, None]).reshape(N, K).astype(f32)
        return self.cache[key]

    def layer(self, l):
        dim, hd = self.dim, self.hd
        base = self.off_layers + l * self.stride
        nv = np.frombuffer(self.d[base:base + 4 * (2 * dim + 2 * hd)].tobytes(), dtype='<f4')
        norms = (nv[:dim], nv[dim:dim + hd], nv[dim + hd:dim + 2 * hd], nv[dim + 2 * hd:])
        qd, kvd = self.nh * hd, self.nkv * hd
        pos = 4 * (2 * dim + 2 * hd)
        offs = []
        for N, K in ((qd, dim), (kvd, dim), (kvd, dim), (dim, qd), (self.hidden, dim), (self.hidden, dim), (dim, self.hidden)):
            pos = a64(pos)
            offs.append((base + pos, N, K))
            pos += N * (K + K // 16)
        return norms, offs

    def mm(self, mats, x, sel):
        """rows of x (one per position) through the matrices; sel[t] names position t's arithmetic"""
        out = None
        for a in sorted(set(sel)):
            rows = np.nonzero(np.array([c == a for c in sel]))[0]
            xa = x[rows]
            if XF[a]:
                xa = XF[a](xa)
            y = np.concatenate([gemm(xa, self.mat(off, N, K, WV[a])) for off, N, K in mats], axis=1)
            if out is None:
                out = np.empty((x.shape[0], y.shape[1]), dtype=f32)
            out[rows] = y
        return out

    def rms(self, x, w):
        return (x * w / np.sqrt((x.astype(np.float64) ** 2).mean(axis=-1, keepdims=True) + self.eps)).astype(f32)

    def forward(self, tokens, sel, sel_head, first, want_x=False):
        """logits for positions first.. of the sequence"""
        T, dim, hd, nh, nkv = len(tokens), self.dim, self.hd, self.nh, self.nkv
        rs = dim + dim // 16
        e = np.stack([np.asarray(self.d[self.off_emb + t * rs: self.off_emb + (t + 1) * rs]) for t in tokens])
        x = (e[:, :dim].view(np.int8).reshape(T, dim // 32, 32).astype(f32)
             * np.ascontiguousarray(e[:, dim:]).view('<f2').reshape(T, dim // 32, 1).astype(f32)).reshape(T, dim)
        inv = np.exp(-np.log(np.float64(self.theta)) * 2 * np.arange(hd // 2) / hd)
        ang = np.arange(T)[:, None] * inv[None, :]
        cos, sin = np.cos(ang).astype(f32)[:, None, :], np.sin(ang).astype(f32)[:, None, :]
        mask = np.triu(np.full((T, T), -np.inf, dtype=f32), 1)

        def rope(v):
            a, b = v[..., :hd // 2], v[..., hd // 2:]
            return np.concatenate([a * cos - b * sin, b * cos + a * sin], axis=-1)

        for l in range(self.L):
            (n_in, n_q, n_k, n_post), offs = self.layer(l)
            qkv = self.mm(offs[0:3], self.rms(x, n_in), sel)
            q = rope(self.rms(qkv[:, :nh * hd].reshape(T, nh, hd), n_q))
            k = rope(self.rms(qkv[:, nh * hd:(nh + nkv) * hd].reshape(T, nkv, hd), n_k))
            v = qkv[:, (nh + nkv) * hd:].reshape(T, nkv, hd)
            att = np.empty((T, nh, hd), dtype=f32)
            for h in range(nh):
                g = h // (nh // nkv)
                s = q[:, h] @ k[:, g].T / f32(np.sqrt(hd)) + mask
                s = np.exp(s - s.max(axis=1, keepdims=True))
                att[:, h] = (s / s.sum(axis=1, keepdims=True)) @ v[:, g]
            x = x + self.mm(offs[3:4], att.reshape(T, nh * hd), sel)
            gu = self.mm(offs[4:6], self.rms(x, n_post), sel)
            g, u = gu[:, :self.hidden], gu[:, self.hidden:]
            x = x + self.mm(offs[6:7], (g / (1 + np.exp(-np.maximum(g, -80))) * u).astype(f32), sel)
        xf = self.rms(x, self.fn)[first:]
        if want_x:
            return xf
        return self.mm([(self.off_emb, self.vocab, dim)], xf, sel_head[first:])


def logp(z):
    z = z.astype(np.float64)
    z -= z.max(axis=1, keepdims=True)
    return z - np.log(np.exp(z).sum(axis=1, keepdims=True))


def main():
    seqs = json.load(open(sys.argv[1]))
    modes = sys.argv[2] if len(sys.argv) > 2 else "URH"
    m = Model(M)
    res = {a: [] for a in modes}
    t0 = time.time()
    for i, (n, toks) in enumerate(seqs):
        T = len(toks)
        first = n - 1                                          # the position that predicts the first reply token
        ref = logp(m.forward(toks, 'F' * T, 'F' * T, first))
        p = np.exp(ref)
        top = ref.argmax(axis=1)
        for a in modes:
            sel = ('R' * n + 'U' * (T - n), 'U' * T) if a == 'H' else (a * T, a * T)
            lp = logp(m.forward(toks, sel[0], sel[1], first))
            kl = (p * (ref - lp)).sum(axis=1)
            t1 = lp.argmax(axis=1)
            nxt = np.array(toks[n:] + [-1])
            res[a].append({"kl": kl.tolist(), "flip": (t1 != top).tolist(), "own": (t1[:-1] == nxt[:-1]).tolist(),
                           "margin": (np.sort(ref, axis=1)[:, -1] - np.sort(ref, axis=1)[:, -2]).tolist()})
        print("seq %d: %d tokens, %d scored, %.0f s" % (i, T, T - first, time.time() - t0), flush=True)
        json.dump(res, open(sys.argv[1].replace(".json", "") + "-res-" + modes + ".json", "w"))
    for a in modes:
        kl = np.concatenate([r["kl"] for r in res[a]])
        fl = np.concatenate([r["flip"] for r in res[a]])
        own = np.concatenate([r["own"] for r in res[a]])
        print("%s: %d positions; KL from float: mean %.5f median %.5f p95 %.5f max %.4f nats; top token differs from float's at %d (%.2f%%); predicts the sequence's own next token at %.1f%%"
              % (a, len(kl), kl.mean(), np.median(kl), np.percentile(kl, 95), kl.max(), fl.sum(), 100 * fl.mean(), 100 * own.mean()))


if __name__ == "__main__":
    main()
