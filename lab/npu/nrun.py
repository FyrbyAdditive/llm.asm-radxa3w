#!/usr/bin/env python3
"""nrun.py TAG [NBENCH] [u-boot line ...]: boot the image in the lab stash, /bench NBENCH times, print the
rates, the [npu] lines and whether each reply is the row-scaled reference, /reboot."""
import re, sys, time
S = "/tmp/claude-1000/s/352080694220/scratchpad/"
LOG = "/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-npu-lab.log"
tag = sys.argv[1]
n = int(sys.argv[2]) if len(sys.argv) > 2 else 1
extra = sys.argv[3:]
STASH = 0x1e00000
import os
WANT = open(S + "npu/" + os.environ.get("REF", "fin2") + "/bench.gen_tok").read().strip()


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
     ["setenv bootargs print_tokens=1", "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
up = wait(lambda t: ("asm-llm> " in t) or ("trap:" in t) or None, 300)
t = since()
m = re.search(r"crc32 for 0a200000.*==> (\w+)", t)
print(tag, "model crc", m.group(1) if m else "?")
dead = up is None or "trap:" in t
for i in range(n):
    if dead:
        break
    have = since().count("[decode]")
    send(["!repl /bench"])
    r = wait(lambda t: (t.count("[decode]") > have and t.rstrip().endswith("asm-llm>")) or ("trap:" in t) or None, 300)
    t = since()
    if r is None or "trap:" in t:
        dead = True
t = since()
for l in t.split("\n"):
    if "tok/s" in l or "trap:" in l or l.startswith("[npu]"):
        print(tag, l.strip()[:230])
g = re.findall(r"GEN_TOKENS:([0-9,]*)", t)
print(tag, "replies: %d, the row-scaled reference: %d" % (len(g), sum(x.strip(",") == WANT for x in g)))
if "trap:" in t:
    r = wait(lambda t: "at the U-Boot prompt" in t.split("trap:")[-1] or None, 90)
    print(tag, "TRAPPED; back at U-Boot" if r else "TRAPPED; no U-Boot prompt")
elif dead:
    print(tag, "NO RESPONSE (hung?)")
else:
    have = t.count("at the U-Boot prompt")
    send(["!rearm", "!repl /reboot"])
    r = wait(lambda t: t.count("at the U-Boot prompt") > have or None, 90)
    print(tag, "rebooted to U-Boot" if r else "no U-Boot prompt after /reboot")
