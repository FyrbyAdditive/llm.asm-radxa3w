#!/usr/bin/env python3
"""parity_board.py TAG IMAGE APLL_WORD: boot the stashed image and run the five
reference prompts at its console; compare generated tokens with the oracle's."""
import json, re, sys, time
S = "/tmp/claude-1000/s/352080694220/scratchpad/"
R = "/home/tim/VSCode/llm.asm-radxa3w/"
LOG = R + "tests/logs/2026-12-08-rowq.log"
tag, image, apll = sys.argv[1:4]
stash = 0x1f00000

def send(lines):
    with open(S + "cmd", "a", encoding="utf-8") as f:
        f.write("".join(l + "\n" for l in lines))

def since():
    d = open(LOG, "rb").read().replace(b"\r", b"")
    i = d.rfind(b"\nRUN " + tag.encode() + b"\n")
    return d[i:].decode("utf-8", "replace") if i >= 0 else ""

def wait(pred, seconds):
    end = time.time() + seconds
    while time.time() < end:
        r = pred(since())
        if r:
            return r
        time.sleep(1)
    return None

send(["echo RUN " + tag,
      "load mmc 1:3 0x08300000 /usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/rk3566-radxa-zero-3w-aic8800ds2.dtb",
      "cp.b 0x%x 0x280000 0x8000" % stash, "mw.l 0x002807d0 " + apll,
      "crc32 0x0a200000 265a90c0", "setenv bootargs max_tokens=192 print_tokens=1", "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
if not wait(lambda t: ("asm-llm> " in t) or None, 240):
    sys.exit("no prompt")
man = json.load(open(R + "tests/expected/parity/MANIFEST.json"))
ok = True
for p in man["prompts"]:
    have = since().count("[decode]")
    pre = ["!repl /clear"] + (["!repl /think"] if p["think"] else [])
    send(pre + ["!repl " + p["prompt"]])
    r = wait(lambda t: (t.count("[decode]") > have and t.rstrip().endswith("asm-llm>")) or ("trap:" in t) or None, 300)
    t = since()
    if not r or "trap:" in t:
        print(tag, p["name"], "NO RESULT"); ok = False; break
    if p["think"]:
        send(["!repl /nothink"])
    gen = re.findall(r"GEN_TOKENS:([0-9,]*)", t)[-1].split(",")
    want = open(S + "npu/" + (sys.argv[4] if len(sys.argv) > 4 else "want") + "/" + p["name"] + ".gen_tok").read().strip().split(",")
    n = min(len(gen), len(want))
    same = gen == want
    ok &= same
    sp = [l.strip() for l in t.split("\n") if "tok/s" in l][-2:]
    print(tag, p["name"], "%d of %d %s" % (sum(a == b for a, b in zip(gen, want)), len(want), "match" if same else "DIFFER"),
          "(generated %d)" % len(gen), "|", " ".join(re.findall(r"\(([0-9.]+ tok/s)", " ".join(sp))))
have = since().count("at the U-Boot prompt")
send(["!rearm", "!repl /reboot"])
r = wait(lambda t: t.count("at the U-Boot prompt") > have or None, 90)
print(tag, "ALL MATCH" if ok else "MISMATCH", "| rebooted" if r else "| no U-Boot prompt")
