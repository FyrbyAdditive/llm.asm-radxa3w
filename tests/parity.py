#!/usr/bin/env python3
"""Whole-engine parity: run tests/run.s on the parity prompts and compare the
reply bytes and both token lists with the oracle's recordings in
tests/expected/parity, at each thread count.

Usage: parity.py --run build/test/run --model models/qwen3-0.6b-q8_0.asmbin
                 [--threads 1,4] [--prefix "qemu-aarch64 -cpu cortex-a76"]
"""
import argparse
import json
import os
import re
import shlex
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--threads", default="1,4")
    ap.add_argument("--prefix", default="")
    ap.add_argument("--expected", default=os.path.join(HERE, "expected", "parity"))
    args = ap.parse_args()

    manifest = json.load(open(os.path.join(args.expected, "MANIFEST.json")))
    failed = False
    for p in manifest["prompts"]:
        want = {
            "text": open(os.path.join(args.expected, p["name"] + ".txt"), "rb").read(),
            "prompt": open(os.path.join(args.expected, p["name"] + ".prompt_tok")).read().strip(),
            "gen": open(os.path.join(args.expected, p["name"] + ".gen_tok")).read().strip(),
        }
        for t in args.threads.split(","):
            cmd = shlex.split(args.prefix) + [args.run, args.model, t, str(p["max_tokens"]),
                                              "1" if p["think"] else "0", p["prompt"]]
            r = subprocess.run(cmd, capture_output=True)
            err = r.stderr.decode(errors="replace")
            m_p = re.search(r"PROMPT_TOKENS:([0-9,]*)", err)
            m_g = re.search(r"GEN_TOKENS:([0-9,]*)", err)
            got = {"text": r.stdout, "prompt": m_p.group(1) if m_p else None,
                   "gen": m_g.group(1) if m_g else None}
            bad = [k for k in want if got[k] != want[k]]
            if r.returncode or bad:
                failed = True
                why = f"exit status {r.returncode}" if r.returncode else "differs in: " + ", ".join(bad)
                print(f"  FAIL  {p['name']:16s} threads={t}  {why}")
                if "gen" in bad and got["gen"]:
                    g, w = got["gen"].split(","), want["gen"].split(",")
                    n = next((i for i, (a, b) in enumerate(zip(g, w)) if a != b), min(len(g), len(w)))
                    print(f"        first {n} generated tokens agree; then got {g[n:n+3]}, want {w[n:n+3]}")
            else:
                print(f"  ok    {p['name']:16s} threads={t}  {p['prompt_tokens']} prompt, "
                      f"{p['gen_tokens']} generated tokens, {len(want['text'])} bytes")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
