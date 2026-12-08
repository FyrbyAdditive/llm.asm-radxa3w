#!/usr/bin/env python3
"""rowq.py --driver build/test/kt [--model M] [--run "qemu-aarch64 -cpu cortex-a55"]

engine/rowq.s against a numpy statement of the same arithmetic, byte for byte,
on random matrices and vectors and on rows of the real model: the row-scaled
copy of a matrix (and a single row of it, as npu.s takes it), a vector's
digits and scale, the matmul for 1 to 32 vectors in one, four and by-bank
shares, and the results made from integer sums computed elsewhere, set and
added, which is how the NPU's rows are finished."""
import argparse, shlex, struct, subprocess, sys
import numpy as np

f32 = np.float32


def record(op, args, bufs, out_len, out_init=b''):
    """the driver's record: header, 12 arguments, buffers, output area"""
    head = 32 + 12 * 8
    offs, blob = [], b''
    for b in bufs:
        offs.append(head + len(blob)); blob += b + b'\0' * (-len(b) % 64)
    out_off = head + len(blob)
    a = [offs[x[1]] if isinstance(x, tuple) else x for x in args]
    a += [0] * (12 - len(a))
    total = out_off + out_len + (-out_len % 64)
    return struct.pack('<4Q12Q', op, total, out_off, out_len, *a) + blob + out_init + b'\0' * (total - out_off - len(out_init))


def convert(W, N, K):
    """rows of K int8 then K/32 f16 scales -> native layout bytes and row scales"""
    nb = K // 32
    m = np.frombuffer(W, dtype=np.uint8).reshape(N, K + 2 * nb)
    q = m[:, :K].view(np.int8).reshape(N, nb, 32).astype(f32)
    s = m[:, K:].copy().view('<f2').reshape(N, nb).astype(f32)
    S = s.max(axis=1)
    with np.errstate(divide='ignore', invalid='ignore'):
        r = np.where(S[:, None] > 0, s / S[:, None], f32(0)).astype(f32)
    q2 = np.rint(q * r[:, :, None]).astype(np.int8)                     # [N][nb][32]
    native = q2.reshape(N // 8, 2, 4, K // 8, 2, 4).transpose(0, 3, 4, 1, 2, 5)      # [N/8][K/8][col half][row half][row][col]
    return native.tobytes(), S.astype('<f4')


def quant(x):
    m = np.abs(x).max()
    k = f32(16256)
    sx = f32(m / k)
    if m == 0:
        X = np.zeros(len(x), dtype=np.int32)
    else:
        X = np.clip(np.rint(x * f32(k / m)), -16256, 16256).astype(np.int32)
    h = (X + 64) >> 7
    return h.astype(np.int8), (X - 128 * h).astype(np.int8), sx


def rows(native, N, K):
    """the row-scaled weights [N][K] from the kernel's layout"""
    return np.frombuffer(native, dtype=np.int8).reshape(N // 8, K // 8, 2, 2, 4, 4).transpose(0, 3, 4, 1, 2, 5).reshape(N, K).astype(np.int64)


def matmul(native, S, xs, N, K):
    w = rows(native, N, K)
    out = []
    for x in xs:
        h, l, sx = quant(x)
        i = 128 * (w @ h.astype(np.int64)) + w @ l.astype(np.int64)
        out.append((i.astype(f32) * (S * sx).astype(f32)).astype('<f4'))
    return np.stack(out)


def sums(native, xs, N, K):
    """what the NPU returns: for each vector its high digits' sums, then its low digits', int32"""
    w = rows(native, N, K)
    out = []
    for x in xs:
        h, l, _ = quant(x)
        out += [w @ h.astype(np.int64), w @ l.astype(np.int64)]
    return np.stack(out).astype('<i4')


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
    ap.add_argument('--model', default='')
    ap.add_argument('--run', default='')
    args = ap.parse_args()
    rng = np.random.default_rng(7)
    recs, wants, names = [], [], []
    mats = [(q8(rng, N, K), N, K) for N, K in ((16, 32), (32, 64), (48, 1024), (16, 3072), (64, 2048), (64, 3072))]
    if args.model:
        d = np.memmap(args.model, dtype=np.uint8, mode='r')
        off_layers, stride = struct.unpack_from('<QQ', d[:128].tobytes(), 80)
        base = off_layers + 5 * stride + ((4 * (2 * 1024 + 2 * 128) + 63) & ~63)
        mats.append((d[base:base + 64 * 1088].tobytes(), 64, 1024))
    for W, N, K in mats:
        native, S = convert(W, N, K)
        recs.append(record(30, [('b', 0), N, K], [W], N * K + 4 * N)); wants.append(native + S.tobytes()); names.append('convert %dx%d' % (N, K))
        w = rows(native, N, K)
        m = np.frombuffer(W, dtype=np.uint8).reshape(N, K + K // 16)
        for r in (0, N // 2, N - 1):
            recs.append(record(34, [('b', 0), K], [m[r].tobytes()], K + 4))
            wants.append(w[r].astype(np.int8).tobytes() + S[r:r + 1].tobytes()); names.append('row %d of %dx%d' % (r, N, K))
        for n in (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 13, 16, 17, 25, 30, 32):
            xs = (rng.standard_normal((n, K)) * rng.uniform(0.1, 30)).astype(f32)
            xs[0, rng.integers(0, K)] *= 200                             # an outlier
            if n == 3:
                xs[1] = 0
            if n == 1:
                h, l, sx = quant(xs[0])
                dg = np.zeros((K // 8, 2, 8), dtype=np.int8)
                dg[:, 0] = h.reshape(-1, 8); dg[:, 1] = l.reshape(-1, 8)
                recs.append(record(31, [('b', 0), K], [xs.tobytes()], 2 * K + 4)); wants.append(dg.tobytes() + sx.tobytes()); names.append('quant %d' % K)
            if N % 16 == 0 and n in (1, 2, 9, 16, 25, 32):
                want = matmul(native, S, xs, N, K)
                init = (rng.standard_normal((n, N)) * 3).astype('<f4')
                for add in (0, 1):
                    recs.append(record(33, [('b', 0), ('b', 1), ('b', 2), N, K, n, add], [sums(native, xs, N, K).tobytes(), S.tobytes(), xs.tobytes()],
                                       4 * n * N, init.tobytes()))
                    wants.append((init + want if add else want).astype('<f4').tobytes()); names.append('sums %dx%d n=%d add %d' % (N, K, n, add))
            for step, bank in ((1, 0), (4, 0), (4, 1)):
                if N // 8 >= step and (not bank or n == 1):
                    recs.append(record(32, [('b', 0), ('b', 1), ('b', 2), N, K, n, step, bank], [native, S.tobytes(), xs.tobytes()], 4 * n * N))
                    wants.append(matmul(native, S, xs, N, K).tobytes()); names.append('matmul %dx%d n=%d step %d bank %d' % (N, K, n, step, bank))
    r = subprocess.run(shlex.split(args.run) + [args.driver], input=b''.join(recs), capture_output=True)
    if r.returncode:
        print('driver exit status', r.returncode); sys.exit(1)
    pos, bad = 0, 0
    for name, want in zip(names, wants):
        got = r.stdout[pos:pos + len(want)]; pos += len(want)
        if got != want:
            bad += 1
            n = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
            print('  FAIL  %s: first difference at byte %d of %d' % (name, n, len(want)))
    print('rowq: %d cases, %d failed' % (len(names), bad))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
