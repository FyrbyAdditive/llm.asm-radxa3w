#!/usr/bin/env python3
"""Record the shipped engine's replies (test-time only).

Since design decision D11 the layers' matmuls are row-scaled, and replies are
this arithmetic's own: the reference engine no longer says what they should
be. What the reference still checks is the verification engine (ROWQ=0), in
tests/parity.py against tests/expected/parity, and the row-scaled kernel is
checked against numpy in tests/rowq.py. These recordings stand between the
two: the host build of the shipped engine on the five parity prompts, at 1
and 4 threads, which must agree byte for byte. Everything else that runs the
shipped engine (other thread counts, an emulated Cortex-A55, the QEMU image,
the board) is compared with them.

Same files as tests/expected/parity, under tests/expected/rowq.

Usage: record_rowq.py --run build/test/run --model models/qwen3-0.6b-q8_0.asmbin
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
THREADS = (1, 4)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for blk in iter(lambda: f.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def run(exe, model, p, threads):
    r = subprocess.run([exe, model, str(threads), str(p["max_tokens"]), "1" if p["think"] else "0", p["prompt"]],
                       capture_output=True, check=True)
    err = r.stderr.decode()
    return (r.stdout, re.search(r"PROMPT_TOKENS:([0-9,]+)", err).group(1), re.search(r"GEN_TOKENS:([0-9,]+)", err).group(1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--out", default=os.path.join(HERE, "expected", "rowq"))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    oracle = json.load(open(os.path.join(HERE, "expected", "parity", "MANIFEST.json")))
    entries = []
    for p in oracle["prompts"]:
        runs = [run(args.run, args.model, p, t) for t in THREADS]
        if any(r != runs[0] for r in runs[1:]):
            sys.exit(f"{p['name']}: output differs between thread counts {THREADS}")
        text, ptok, gtok = runs[0]
        want = open(os.path.join(HERE, "expected", "parity", p["name"] + ".prompt_tok")).read().strip()
        if ptok != want:
            sys.exit(f"{p['name']}: the prompt's tokens are not the oracle's")
        with open(os.path.join(args.out, p["name"] + ".txt"), "wb") as f:
            f.write(text)
        for ext, val in ((".prompt_tok", ptok), (".gen_tok", gtok)):
            with open(os.path.join(args.out, p["name"] + ext), "w") as f:
                f.write(val + "\n")
        entries.append({"name": p["name"], "prompt": p["prompt"], "max_tokens": p["max_tokens"], "think": p["think"],
                        "prompt_tokens": ptok.count(",") + 1, "gen_tokens": gtok.count(",") + 1,
                        "text_sha256": hashlib.sha256(text).hexdigest()})
        print(f"  {p['name']:16s} prompt_tok={entries[-1]['prompt_tokens']:3d} gen_tok={entries[-1]['gen_tokens']:3d} bytes={len(text)}")
    manifest = {"sampling": "greedy (temp 0)", "threads_checked": list(THREADS),
                "arithmetic": "row-scaled layers (docs/DESIGN.md D11), recorded from this tree's host build",
                "model_sha256": sha256(args.model), "prompts": entries}
    with open(os.path.join(args.out, "MANIFEST.json"), "w") as f:
        json.dump(manifest, f, indent=2, ensure_ascii=False)
        f.write("\n")


if __name__ == "__main__":
    main()
