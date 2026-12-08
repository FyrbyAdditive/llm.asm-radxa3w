#!/usr/bin/env python3
"""cmp.py RUN_A RUN_B THREADS[,..]: replies and tokens of two builds on the five parity prompts"""
import json, subprocess, sys
E = "/home/tim/VSCode/llm.asm-radxa3w/tests/expected/parity"
M = "/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin"
bad = 0
for p in json.load(open(E + "/MANIFEST.json"))["prompts"]:
    a = [str(p["max_tokens"]), "1" if p["think"] else "0", p["prompt"]]
    ref = subprocess.run([sys.argv[2], M, "4"] + a, capture_output=True)
    for t in sys.argv[3].split(","):
        r = subprocess.run([sys.argv[1], M, t] + a, capture_output=True)
        same = r.stdout == ref.stdout and r.returncode == 0
        bad += not same
        print(p["name"], "threads", t, "same" if same else "DIFFERS", len(r.stdout), "bytes")
sys.exit(bad)
