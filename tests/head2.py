#!/usr/bin/env python3
"""head2.py --driver build/test/kt: engine/head2.s on random matrices. What it leaves in the logits array must have
the shipped kernel's logits' largest in the same (first) place: a row is either its logit as engine/matmul.s gives
it, bit for bit, or an upper limit of that below the lower limit the first pass found, which itself is no more
than the largest logit. The kernel's own logits come from the same driver (they are checked against the oracle's
vectors by tests/kernels.py)."""
import argparse, struct, subprocess, sys
import numpy as np

f32 = np.float32


def record(op, args, bufs, out_len):
    """the driver's record: header, 12 arguments, buffers, output area"""
    head = 32 + 12 * 8
    offs, blob = [], b''
    for b in bufs:
        offs.append(head + len(blob)); blob += b + b'\0' * (-len(b) % 64)
    out_off = head + len(blob)
    a = [offs[x[1]] if isinstance(x, tuple) else x for x in args]
    a += [0] * (12 - len(a))
    total = out_off + out_len + (-out_len % 64)
    return struct.pack('<4Q12Q', op, total, out_off, out_len, *a) + blob + b'\0' * (total - out_off)


def q8(rng, N, K):
    """a random Q8_0 matrix in the file's row format"""
    w = rng.standard_normal((N, K)).astype(f32) * rng.uniform(0.01, 2.0, (N, 1)).astype(f32)
    w[rng.integers(0, N)] = 0                                   # a row of zeros
    w[rng.integers(0, N), :32] = 0                              # a block of zeros
    b = w.reshape(N, K // 32, 32)
    s16 = (np.abs(b).max(axis=2) / f32(127)).astype(np.float16)
    se = s16.astype(f32)
    with np.errstate(divide='ignore', invalid='ignore'):
        q = np.clip(np.rint(b * np.where(se > 0, f32(1) / se, f32(0))[:, :, None]), -127, 127).astype(np.int8)
    return np.concatenate([q.reshape(N, K).view(np.uint8), s16.astype('<f2').view(np.uint8).reshape(N, -1)], axis=1).tobytes()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--driver', required=True)
    ap.add_argument('--run', default='', help='a command to run the driver under')
    args = ap.parse_args()
    rng = np.random.default_rng(11)
    recs, checks = [], []
    for N, K in ((64, 128), (256, 1024), (2048, 1024), (512, 2048), (4, 96), (12, 160), (8, 4096)):
        W = q8(rng, N, K)
        gain = (rng.standard_normal(K) * rng.uniform(0.5, 3, K)).astype('<f4')
        for case in range(6):
            x = (rng.standard_normal(K) * rng.uniform(0.1, 30)).astype(f32)
            if case == 1:
                x[rng.integers(0, K, 3)] *= 200                       # outliers
            if case == 2:
                x[:] = 0
            if case == 3:                                              # along a row: one clear winner
                w = np.frombuffer(W, dtype=np.uint8).reshape(N, K + K // 16)[rng.integers(0, N), :K].view(np.int8)
                x = (w.astype(f32) + rng.standard_normal(K).astype(f32) * 20).astype(f32)
            if case == 4:
                x = (x * np.abs(gain)).astype(f32)                     # largest where the kept columns are
            xb = x.astype('<f4').tobytes()
            recs.append(record(19, [1, ('b', 0), ('b', 1), K, 0, N], [W, xb], 4 * N))
            for shares in (1, 3, 4):
                recs.append(record(40, [('b', 0), ('b', 1), ('b', 2), N, K, shares], [W, gain.tobytes(), xb], 4 * N + 8))
                checks.append(('%dx%d case %d shares %d' % (N, K, case, shares), N, case, shares == 1))
    r = subprocess.run(args.run.split() + [args.driver], input=b''.join(recs), capture_output=True)
    if r.returncode:
        print('driver exit status', r.returncode); sys.exit(1)
    pos, bad, redone, rows, clear, clear_rows = 0, 0, 0, 0, 0, 0
    for name, N, case, first in checks:
        if first:
            exact = np.frombuffer(r.stdout[pos:pos + 4 * N], dtype='<f4'); pos += 4 * N
        out = np.frombuffer(r.stdout[pos:pos + 4 * N], dtype='<f4'); lower = np.frombuffer(r.stdout[pos + 4 * N:pos + 4 * N + 4], dtype='<f4')[0]
        count = struct.unpack_from('<I', r.stdout, pos + 4 * N + 4)[0]; pos += 4 * N + 8
        other = out.view(np.uint32) != exact.view(np.uint32)
        why = []
        if np.argmax(out) != np.argmax(exact):
            why.append('largest at %d, should be %d' % (np.argmax(out), np.argmax(exact)))
        if not lower <= exact.max():
            why.append('lower limit %g above the largest logit %g' % (lower, exact.max()))
        if (out[other] < exact[other]).any():
            why.append('%d rows below their logit' % (out[other] < exact[other]).sum())
        if (out[other] >= lower).any():
            why.append('%d rows not redone but not below the lower limit' % (out[other] >= lower).sum())
        if count < 1 or count > N or other.sum() > N - count:
            why.append('%d rows redone, but %d are not their logits' % (count, other.sum()))
        redone += count; rows += N
        if case == 3:
            clear += count; clear_rows += N
        if why:
            bad += 1
            print('  FAIL  %s: %s' % (name, '; '.join(why)))
    print('head2: %d cases, %d failed; %.1f%% of rows redone, %.1f%% where one row stands out' % (len(checks), bad, 100 * redone / rows, 100 * clear / clear_rows))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
