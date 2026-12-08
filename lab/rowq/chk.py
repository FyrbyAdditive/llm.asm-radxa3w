#!/usr/bin/env python3
"""chk.py RUN THREADS[,..]: generated tokens of a host build (prompt batches row-scaled) against npu/want"""
import json, re, subprocess, sys
E = "/home/tim/VSCode/llm.asm-radxa3w/tests/expected/parity"
M = "/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin"
W = "/tmp/claude-1000/s/352080694220/scratchpad/npu/" + (sys.argv[3] if len(sys.argv) > 3 else "want") + "/"
bad = 0
for p in json.load(open(E + "/MANIFEST.json"))["prompts"]:
    want = open(W + p["name"] + ".gen_tok").read().strip()
    for t in sys.argv[2].split(","):
        r = subprocess.run([sys.argv[1], M, t, "192", "1" if p["think"] else "0", p["prompt"]], capture_output=True)
        m = re.search(r"GEN_TOKENS:([0-9,]*)", r.stderr.decode())
        got = m.group(1).strip(",") if m else ""
        ok = got == want and r.returncode == 0
        bad += not ok
        print("  ok   " if ok else "  FAIL ", p["name"], "threads", t, len(got.split(",")), "tokens", "" if ok else "exit %d" % r.returncode)
print("chk:", "all the same as the first build's" if not bad else "%d differ" % bad)
sys.exit(bad)
