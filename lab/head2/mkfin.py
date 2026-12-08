#!/usr/bin/env python3
"""mkfin.py RUN OUTDIR: a host build's generated tokens for the bench prompt, the long prompt and the five parity prompts."""
import json, re, subprocess, sys, zlib
E = "/home/tim/VSCode/llm.asm-radxa3w/tests/expected/parity"
M = "/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin"
run, out = sys.argv[1:3]
jobs = [("bench", "192", "0", "Explain how a CPU cache works in 3 concise sentences."),
        ("long", "2000", "0", "Write a very long and detailed history of computing, decade by decade, from 1940 to 2020.")]
jobs += [(p["name"], "192", "1" if p["think"] else "0", p["prompt"]) for p in json.load(open(E + "/MANIFEST.json"))["prompts"]]
for name, n, think, prompt in jobs:
    r = subprocess.run([run, M, "4", n, think, prompt], capture_output=True)
    g = re.search(r"GEN_TOKENS:([0-9,]*)", r.stderr.decode()).group(1).strip(",")
    open(out + "/" + name + ".gen_tok", "w").write(g + "\n")
    print(name, g.count(",") + 1, "tokens, crc", hex(zlib.crc32(g.encode())), "exit", r.returncode, flush=True)
