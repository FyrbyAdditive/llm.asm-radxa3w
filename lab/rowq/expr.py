#!/usr/bin/env python3
"""exp.py TAG IMAGE APLL_WORD SCLK_DIV ACLK_DIV "BOOTARGS" NBENCH [extra u-boot line ...]
One board run: restore the stashed image, patch the PLL word, set the cluster
bus dividers, boot, /bench NBENCH times, /reboot back to U-Boot."""
import re
import sys
import time

S = "/tmp/claude-1000/s/352080694220/scratchpad/"
LOG = "/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-rowq.log"
tag, image, apll, sdiv, adiv, args, n = sys.argv[1:8]
extra = sys.argv[8:]
n = int(n)
stash = {"ship": 0x1000000, "prof": 0x1100000, "cand": 0x1200000, "wfe": 0x1300000, "b16": 0x1400000, "b32": 0x1500000, "bus": 0x1200000, "pf": 0x1300000, "nop1": 0x1400000, "prof2": 0x1100000, "nsilu": 0x1400000, "lab": 0x1500000, "tail": 0x1600000, "zva": 0x1700000, "bank2": 0x1800000, "slab": 0x1900000, "msch": 0x1b00000, "r2a": 0x1c00000, "r2b": 0x1d00000, "r2c": 0x1e00000, "nlab": 0x1f00000}[image]
apll_at = 0x2807d0 if image in ("msch", "r2a", "r2b", "r2c", "nlab") else 0x2807c8 if image in ("bus", "pf", "nop1", "prof2", "nsilu", "lab", "tail", "zva", "bank2", "slab") else 0x2807b8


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
        t = since()
        r = pred(t)
        if r:
            return r
        time.sleep(1)
    return None


send(["echo RUN " + tag,
      "load mmc 1:3 0x08300000 /usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/rk3566-radxa-zero-3w-aic8800ds2.dtb",
      "cp.b 0x%x 0x280000 0x8000" % stash,
      "mw.l 0x%08x " % apll_at + apll,
      "crc32 0x0a200000 265a90c0",
      "mw.l 0xfdd20108 0x000f000%d" % int(sdiv),
      "mw.l 0xfdd20114 0x1f000%d00" % int(adiv)] + extra +
     ["md.l 0xfdd20108 1", "md.l 0xfdd20114 1",
      "setenv bootargs " + args,
      "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
up = wait(lambda t: ("asm-llm> " in t) or ("trap:" in t) or None, 240)
t = since()
m = re.search(r"crc32 for 0a200000.*==> (\w+)", t)
print(tag, "model crc", m.group(1) if m else "?")
m = re.search(r"cores : .*", t)
print(tag, m.group(0).strip() if m else "no banner")
dead = up is None or "trap:" in t
for i in range(n):
    if dead:
        break
    have = since().count("[decode]")
    send(["!repl /bench"])
    r = wait(lambda t: (t.count("[decode]") > have and t.rstrip().endswith("asm-llm>"))
             or ("trap:" in t) or None, 150)
    t = since()
    if r is None or "trap:" in t:
        dead = True
t = since()
show = False
for l in t.split("\n"):
    if "tok/s" in l or "trap:" in l:
        print(tag, l.strip()[:110])
    elif show and l.strip() and l[:1].isdigit():
        print(tag, "   ", l.strip()[:110])
    show = ("[decode]" in l) or (show and l[:1].isdigit())
toks = re.findall(r"GEN_TOKENS:(\S+)", t)
print(tag, "gen", [hex(__import__("zlib").crc32(x.encode())) for x in toks], "n", [x.count(",") + 1 for x in toks])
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
