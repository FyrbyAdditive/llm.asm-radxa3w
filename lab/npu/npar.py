#!/usr/bin/env python3
"""npar.py TAG [u-boot line ...]: boot the image in the lab stash and give it the prompts of lens/lens.json
(17 lengths, so every batch size from 1 to 16 ends a prompt), 24 tokens each; compare the replies with the
host's row-scaled build; print the [npu] lines; /reboot."""
import json, re, sys, time
S = "/tmp/claude-1000/s/352080694220/scratchpad/"
LOG = "/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-npu-lab.log"
tag = sys.argv[1]
extra = sys.argv[2:]
STASH = 0x1e00000


def send(lines):
    with open(S + "cmd", "a") as f:
        f.write("".join(l + "\n" for l in lines))


def since():
    d = open(LOG, "rb").read().replace(b"\r", b"")
    i = d.rfind(b"\nRUN " + tag.encode() + b"\n")
    return d[i:].decode("latin1") if i >= 0 else ""


def wait(pred, seconds):
    end = time.time() + seconds
    while time.time() < end:
        r = pred(since())
        if r:
            return r
        time.sleep(1)
    return None


assert ("RUN " + tag + "\n") not in open(LOG, "rb").read().replace(b"\r", b"").decode("latin1"), "label used before"
send(["echo RUN " + tag,
      "load mmc 1:3 0x08300000 /usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/rk3566-radxa-zero-3w-aic8800ds2.dtb",
      "cp.b 0x%x 0x280000 0x8000" % STASH,
      "md.l 0x002807d0 1",
      "crc32 0x0a200000 265a90c0"] + extra +
     ["setenv bootargs print_tokens=1 max_tokens=24", "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
if not wait(lambda t: ("asm-llm> " in t) or ("trap:" in t) or None, 300) or "trap:" in since():
    sys.exit(tag + " no prompt")
ok = 0
jobs = json.load(open(S + "npu/lens/lens.json"))
for j in jobs:
    have = since().count("[decode]")
    send(["!repl /clear", "!repl " + j["prompt"]])
    r = wait(lambda t: (t.count("[decode]") > have and t.rstrip().endswith("asm-llm>")) or ("trap:" in t) or None, 120)
    t = since()
    if not r or "trap:" in t:
        print(tag, j["ptok"], "NO RESULT"); break
    gen = re.findall(r"GEN_TOKENS:([0-9,]*)", t)[-1].strip(",")
    pre = [l.strip() for l in t.split("\n") if "[prefill]" in l][-1]
    same = gen == j["gen"]
    ok += same
    print(tag, "%s prompt tokens: %s | %s" % (j["ptok"], "same" if same else "DIFFERENT", pre))
have = since().count("[decode]")
send(["!repl /bench"])
wait(lambda t: (t.count("[decode]") > have and t.rstrip().endswith("asm-llm>")) or ("trap:" in t) or None, 120)
t = since()
for l in t.split("\n"):
    if "trap:" in l or l.startswith("[npu]"):
        print(tag, l.strip()[:230])
print(tag, "%d of %d replies are the host's" % (ok, len(jobs)))
have = t.count("at the U-Boot prompt")
send(["!rearm", "!repl /reboot"])
r = wait(lambda t: t.count("at the U-Boot prompt") > have or None, 90)
print(tag, "rebooted to U-Boot" if r else "no U-Boot prompt after /reboot")
