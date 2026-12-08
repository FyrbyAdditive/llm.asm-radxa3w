#!/usr/bin/env python3
"""long.py TAG IMAGE MAXTOK: one long generation, to see decode at long contexts."""
import re, sys, time
S = "/tmp/claude-1000/s/352080694220/scratchpad/"
R = "/home/tim/VSCode/llm.asm-radxa3w/"
LOG = R + "tests/logs/2026-12-08-rowq.log"
tag, image, maxtok = sys.argv[1:4]
extra = sys.argv[4:]
stash = 0x1f00000
def send(lines):
    with open(S + "cmd", "a") as f:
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
      "cp.b 0x%x 0x280000 0x8000" % stash, "mw.l 0x002807d0 0x7fff2076"] + extra + [
      "crc32 0x0a200000 265a90c0", "setenv bootargs print_tokens=1 max_tokens=%s" % maxtok, "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
if not wait(lambda t: ("asm-llm> " in t) or None, 240):
    sys.exit("no prompt")
send(["!repl Write a very long and detailed history of computing, decade by decade, from 1940 to 2020."])
r = wait(lambda t: ("[decode]" in t and t.rstrip().endswith("asm-llm>")) or ("trap:" in t) or None, 1500)
t = since()
show = False
for l in t.split("\n"):
    if "tok/s" in l or "trap:" in l:
        print(tag, l.strip()[:110])
    elif show and l.strip() and l[:1].isdigit():
        print(tag, "   ", l.strip()[:110])
    show = ("[decode]" in l) or (show and l[:1].isdigit())
g = re.findall(r"GEN_TOKENS:(\S+)", t)
print(tag, "gen", [hex(__import__("zlib").crc32(x.encode())) for x in g], [x.count(",") + 1 for x in g])
have = t.count("at the U-Boot prompt")
send(["!rearm", "!repl /reboot"])
r = wait(lambda t: t.count("at the U-Boot prompt") > have or None, 90)
print(tag, "rebooted" if r else "no U-Boot prompt")
