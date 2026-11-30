#!/usr/bin/env python3
"""Compare engine routines with the oracle's kernel vectors.

For each kernel in tests/expected/kernels/MANIFEST.json that the engine has a
routine for, feeds <chunk>.in to the driver (tests/kt.s) and compares its
stdout with <chunk>.out, case by case. Kernels on the dropped list are named
as skipped; a kernel that is neither ported nor dropped is an error, so a new
vector set cannot go unnoticed.

Usage: kernels.py --driver build/test/kt [--run "qemu-aarch64 -cpu cortex-a76"]
                  [--kernel name[,name]] [--todo name[,name]]
"""
import argparse
import hashlib
import json
import os
import shlex
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

# oracle kernel name -> our routine
PORTED = {
    "fast_expf_avx2": "expf4 (two calls)",
    "fast_expf_scalar": "expf1",
    "fast_sincos_f64": "sincos64",
    "log_f64": "log64",
    "exp_f64": "exp64",
    "init_rope_freqs": "rope_init",
    "compute_rope_cs": "rope_cs",
    "rope_apply_avx2": "rope_apply",
    "rmsnorm_avx2": "rmsnorm",
    "softmax_avx2": "softmax",
    "silu_mul_avx2": "silu_mul",
    "vec_add_avx2": "vec_add",
    "argmax_f32": "argmax",
    "sample_top_p": "sample_top_p",
    "quantize_x_q8_0": "quant_x",
    "dequant_row_q8_0": "dequant_row",
    "matmul_q8_0_range": "matmul_range",
    "dot_f32_avx2": "dot_f32",
    "saxpy_f32_avx2": "saxpy_f32",
}
# oracle kernel name -> why we have no routine for it (docs/DESIGN.md, section 7)
DROPPED = {
    "fast_sincosf": "no caller",
    "matmul_set_fp16": "one format, fp16 scales",
    "syscalls_str": "oracle's Linux helpers",
    "syscalls_write": "oracle's Linux helpers",
    "contract_a64": "oracle's own register contracts",
    "sigmoid_mul_avx2": "Qwen3.5",
    "scale_f32_avx2": "Qwen3.5",
    "test_math": "oracle's own test binary",
}
# Kernels whose records select fp32 (v1) or fp16 (v2) scales in a[0]: only
# the fp16 cases apply to us.
FP16_ONLY = {"dequant_row_q8_0", "matmul_q8_0_range"}
# The shipped sdot kernel is defined for weights in [-127, 127], which is all
# the exporter writes. Cases that plant a weight of -128 apply only to the
# verification kernel (EXACT=1), which must pass them.
def has_minus_128(rec):
    """True if a matmul record has a -128 weight in the rows it computes."""
    a = struct.unpack_from("<12Q", rec, 32)
    w, k, r0, r1 = a[1], a[3], a[4], a[5]
    stride = k + k // 16
    return any(b"\x80" in rec[w + r * stride: w + r * stride + k] for r in range(r0, r1))


def records(blob):
    """Yield (a0, record) for each record of an input chunk."""
    off = 0
    while off < len(blob):
        rec_len, = struct.unpack_from("<Q", blob, off + 8)
        a0, = struct.unpack_from("<Q", blob, off + 32)
        yield a0, blob[off:off + rec_len]
        off += rec_len


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--driver", required=True)
    ap.add_argument("--run", default="", help="command prefix, e.g. qemu-aarch64 -cpu cortex-a76")
    ap.add_argument("--vectors", default=os.path.join(HERE, "expected", "kernels"))
    ap.add_argument("--kernel", default="", help="only these oracle kernel names")
    ap.add_argument("--sdot", action="store_true",
                    help="driver has the shipped sdot kernel: skip matmul cases with a -128 weight")
    ap.add_argument("--todo", default="", help="ported names not yet written: report, do not run")
    args = ap.parse_args()

    manifest = json.load(open(os.path.join(args.vectors, "MANIFEST.json")))
    only = set(filter(None, args.kernel.split(",")))
    todo = set(filter(None, args.todo.split(",")))
    cmd = shlex.split(args.run) + [os.path.abspath(args.driver)]
    failed = False

    for k in manifest["kernels"]:
        name = k["name"]
        if only and name not in only:
            continue
        if name in DROPPED:
            print(f"  skip  {name:20s} dropped: {DROPPED[name]}")
            continue
        if name not in PORTED:
            print(f"  FAIL  {name:20s} neither ported nor dropped")
            failed = True
            continue
        if name in todo:
            print(f"  todo  {name:20s} {PORTED[name]}")
            continue
        n_ok = n_bad = n_skip = 0
        first = ""
        for c in k["chunks"]:
            blob = open(os.path.join(args.vectors, c["base"] + ".in"), "rb").read()
            want = open(os.path.join(args.vectors, c["base"] + ".out"), "rb").read()
            if hashlib.sha256(blob).hexdigest() != c["sha256_in"] or \
               hashlib.sha256(want).hexdigest() != c["sha256_out"]:
                sys.exit(f"{c['base']}: vector files do not match the manifest; regenerate them")
            use = [a0 == 1 or name not in FP16_ONLY for a0, _ in records(blob)]
            if args.sdot and name == "matmul_q8_0_range":
                use = [u and not has_minus_128(r) for u, (_, r) in zip(use, records(blob))]
            feed = b"".join(r for (_, r), u in zip(records(blob), use) if u)
            p = subprocess.run(cmd, input=feed, capture_output=True)
            if p.returncode:
                sys.exit(f"{name}: driver exit status {p.returncode} on {c['base']}")
            got, g, w = p.stdout, 0, 0
            for i, (n, u) in enumerate(zip(c["out_lens"], use)):
                if not u:
                    n_skip += 1
                elif got[g:g + n] == want[w:w + n]:
                    n_ok += 1
                else:
                    n_bad += 1
                    first = first or c["labels"][i]
                w += n
                g += n if u else 0
        if n_bad:
            failed = True
            print(f"  FAIL  {name:20s} {PORTED[name]}: {n_bad} of {n_ok + n_bad} cases differ, first: {first}")
        else:
            note = f" ({n_skip} cases not applicable: fp32 scales or a -128 weight)" if n_skip else ""
            print(f"  ok    {name:20s} {PORTED[name]}: {n_ok} cases{note}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
