#!/usr/bin/env python3
"""Record the parity references from the oracle engine (test-time only).

Runs the reference Linux engine (exact build) on upstream's five parity
prompts (scripts/verify_os.py) at 1 and 4 threads, requires both runs to be
byte-identical, and writes per prompt under tests/expected/parity/:

    <name>.txt          generated text, raw stdout bytes
    <name>.prompt_tok   prompt token ids, comma-separated
    <name>.gen_tok      generated token ids, comma-separated
    MANIFEST.json       prompts, settings, model and oracle hashes

Usage: record_refs.py --oracle build/oracle/a64/exact/asm-llm
                      --model models/qwen3-0.6b-q8_0.asmbin
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys

# name, prompt, max_tokens, think  -- upstream scripts/verify_os.py
PROMPTS = [
    ("phase1-cache-64", "Explain the difference between L1, L2, and L3 CPU caches and why cache locality matters.", 64, False),
    ("en-concise-64", "Explain how a CPU cache works in 3 concise sentences.", 64, False),
    ("ru-utf8-64", "Объясни в двух предложениях, как работает стек вызовов в процессоре.", 64, False),
    ("logic-math-96", "If Alice has 3 apples and Bob gives her 4 more, then she eats 2, how many apples does Alice have?", 96, False),
    ("think-mode-192", "What is 17 * 23?", 192, True),
]
THREADS = (1, 4)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for blk in iter(lambda: f.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def run(oracle, model, prompt, n, think, threads):
    cmd = [oracle, "-m", model, "-p", prompt, "-n", str(n), "-t", str(threads), "--print-tokens"]
    if think:
        cmd.append("--think")
    r = subprocess.run(cmd, capture_output=True, check=True)
    err = r.stderr.decode()
    ptok = re.search(r"PROMPT_TOKENS:([0-9,]+)", err).group(1)
    gtok = re.search(r"GEN_TOKENS:([0-9,]+)", err).group(1)
    return r.stdout, ptok, gtok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--oracle", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "expected", "parity"))
    ap.add_argument("--oracle-rev", default="", help="git revision of the oracle's source")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    entries = []
    for name, prompt, n, think in PROMPTS:
        runs = [run(args.oracle, args.model, prompt, n, think, t) for t in THREADS]
        if any(r != runs[0] for r in runs[1:]):
            sys.exit(f"{name}: output differs between thread counts {THREADS}")
        text, ptok, gtok = runs[0]
        with open(os.path.join(args.out, name + ".txt"), "wb") as f:
            f.write(text)
        for ext, val in ((".prompt_tok", ptok), (".gen_tok", gtok)):
            with open(os.path.join(args.out, name + ext), "w") as f:
                f.write(val + "\n")
        entries.append({"name": name, "prompt": prompt, "max_tokens": n, "think": think,
                        "prompt_tokens": ptok.count(",") + 1, "gen_tokens": gtok.count(",") + 1,
                        "text_sha256": hashlib.sha256(text).hexdigest()})
        print(f"  {name:16s} prompt_tok={entries[-1]['prompt_tokens']:3d} "
              f"gen_tok={entries[-1]['gen_tokens']:3d} bytes={len(text)}")

    manifest = {"sampling": "greedy (temp 0)", "threads_checked": list(THREADS),
                "model_sha256": sha256(args.model), "oracle_sha256": sha256(args.oracle),
                "oracle_rev": args.oracle_rev, "prompts": entries}
    with open(os.path.join(args.out, "MANIFEST.json"), "w") as f:
        json.dump(manifest, f, indent=2, ensure_ascii=False)
        f.write("\n")


if __name__ == "__main__":
    main()
