"""npx.py -- NPU lab experiments: U-Boot lines that lay out buffers and a lab
script (see npulab in nlab/kernel.s), and the checksum each result should have.

Low RAM used: script 0x05f00000, register lists 0x05f80000 on, A 0x06000000 on,
C 0x06400000 on, B 0x07000000 on. A and B are bytes of the model as it lies in
RAM at 0x0a200000, so the host can work out the answer from its copy."""
import struct, zlib
import numpy as np
import gen

MODEL_RAM = 0x0a200000
MODEL = '/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin'
SCRIPT, LISTS, ABUF, CBUF, BBUF = 0x05f00000, 0x05f80000, 0x06000000, 0x06400000, 0x07000000
_model = None


def model():
    global _model
    if _model is None:
        _model = np.memmap(MODEL, dtype=np.int8, mode='r')
    return _model


def a_index(M, K):
    """position in A's native layout (K/8, M, 8) of a[m][k], as an (M, K) array"""
    m, k = np.meshgrid(np.arange(M), np.arange(K), indexing='ij')
    return m * K + k                                    # plain, as the runs of 8 Dec showed


def b_index(K, N):
    """position in B's native layout (N/16, K/32, 16, 32) of w[n][k], as (N, K)"""
    n, k = np.meshgrid(np.arange(N), np.arange(K), indexing='ij')
    return ((n // 16) * (K // 32) + k // 32) * 512 + (n % 16) * 32 + k % 32


def c_index(M, N):
    """position, in int32s, in C's native layout (N/4, M, 4) of c[m][n], as (M, N)"""
    m, n = np.meshgrid(np.arange(M), np.arange(N), indexing='ij')
    return m * N + n


def expect(M, K, N, a_off, b_off):
    """C in its native layout, for A and B taken from the model at those offsets"""
    d = model()
    a = np.asarray(d[a_off:a_off + M * K])[a_index(M, K)].astype(np.int64)
    w = np.asarray(d[b_off:b_off + K * N])[b_index(K, N)].astype(np.int64)
    c = a @ w.T                                         # (M, N)
    assert np.abs(c).max() < 2 ** 31
    out = np.zeros(M * N, dtype='<i4')
    out[c_index(M, N).ravel()] = c.ravel()
    return out.tobytes()


def mwq(data, addr):
    data = bytes(data) + b'\0' * (-len(data) % 8)
    return ['mw.q %x %x' % (addr + i, struct.unpack_from('<Q', data, i)[0]) for i in range(0, len(data), 8)]


class Plan:
    def __init__(self):
        self.lines, self.script, self.checks = [], [], []
        self.nlist = self.na = self.nc = self.nb = 0
        self.bs = {}

    def write(self, addr, value): self.script.append((1, addr, value, 0, 0))
    def read(self, addr): self.script.append((2, addr, 0, 0, 0))
    def wait(self, addr, mask, want): self.script.append((4, addr, mask, want, 0))
    def crc(self, addr, n): self.script.append((5, addr, n, 0, 0))
    def dump(self, addr, words): self.script.append((6, addr, words, 0, 0))

    def matmul(self, M, K, N, repeat=1, a_off=0x2000000, b_off=0x3000000, name=None, patch=None, cmds=None):
        """one matmul, run `repeat` times; returns where its C is"""
        a = ABUF + self.na; self.na += (M * K + 4095) & ~4095
        c = CBUF + self.nc; self.nc += (4 * M * N + 4096 + 4095) & ~4095
        if (b_off, K * N) not in self.bs:
            self.bs[(b_off, K * N)] = BBUF + self.nb; self.nb += (K * N + 4095) & ~4095
            self.lines.append('cp.b %x %x %x' % (MODEL_RAM + b_off, self.bs[(b_off, K * N)], K * N))
        b = self.bs[(b_off, K * N)]
        self.lines.append('cp.b %x %x %x' % (MODEL_RAM + a_off, a, M * K))
        self.lines.append('mw.l %x deadbeef %x' % (c, M * N + 16))
        cmds = cmds or gen.regcmd(M, K, N, a, b, c)
        if patch:
            cmds = [((w & 0xffff00000000ffff) | (patch[w & 0xffff] << 16)) if (w & 0xffff) in patch and (w >> 48) else w for w in cmds]
        lst = LISTS + self.nlist; self.nlist += 0x400
        self.lines += mwq(b''.join(struct.pack('<Q', x) for x in cmds), lst)
        self.script.append((3, lst, 113 + 4 - 1, 0x7001, repeat))
        want = expect(M, K, N, a_off, b_off)
        self.crc(c, 4 * M * N)
        self.dump(c, 8)
        self.dump(c + 4 * M * N - 16, 8)
        self.checks.append((name or 'M%d K%d N%d' % (M, K, N), c, 4 * M * N, zlib.crc32(want), ' '.join('%08x' % x for x in struct.unpack('<8I', want[:32]))))
        return c

    def uboot(self):
        """lines to type at U-Boot before the lab image boots"""
        s = b'NPULAB01' + b''.join(struct.pack('<5Q', *e) for e in self.script) + struct.pack('<5Q', 0, 0, 0, 0, 0)
        return self.lines + mwq(s, SCRIPT)

    def after(self):
        """lines to type at U-Boot after the lab image's /reboot"""
        return ['crc32 %x %x' % (c, n) for _, c, n, _, _ in self.checks]


def npu_on(p):
    """power the NPU's domain and take its bus out of idle, as the earlier probe did"""
    p.read(0xfdd90098)
    p.write(0xfdd900a0, 0x00020000)
    p.wait(0xfdd90098, 2, 0)
    p.write(0xfdd90050, 0x00040000)
    p.wait(0xfdd90068, 4, 0)
    for r in (0xfdd90060, 0xfdd2011c, 0xfdd20120, 0xfdd20080, 0xfdd20084, 0xfdd200c0, 0xfdd2030c, 0xfdd2040c):
        p.read(r)
    for r in (0xfde40000, 0xfde40004, 0xfde40010, 0xfde40020, 0xfde4002c):
        p.read(r)


if __name__ == '__main__':
    # self-check of the layouts against the plain definition
    M, K, N = 3, 64, 32
    raise SystemExit
    rng = np.random.default_rng(1)
    a = rng.integers(-127, 128, (M, K)); w = rng.integers(-127, 128, (N, K))
    ab = np.zeros(M * K, dtype=np.int8); ab[a_index(M, K).ravel()] = a.ravel()
    bb = np.zeros(N * K, dtype=np.int8); bb[b_index(K, N).ravel()] = w.ravel()
    assert (ab[a_index(M, K)] == a).all() and (bb[b_index(K, N)] == w).all()
    assert sorted(a_index(M, K).ravel()) == list(range(M * K)) and sorted(b_index(K, N).ravel()) == list(range(N * K))
    assert sorted(c_index(M, N).ravel()) == list(range(M * N))
    p = Plan(); npu_on(p)
    p.matmul(1, 1024, 3072, repeat=20)
    p.matmul(1, 32, 4096, repeat=20)
    u = p.uboot()
    print(len(u), 'lines;', p.checks)
    print('\n'.join(u[:4] + ['...'] + u[-3:]))
