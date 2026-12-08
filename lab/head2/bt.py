#!/usr/bin/env python3
"""bt.py TAG: boot the stashed image (0x1f00000) and time from U-Boot echoing booti to the image's prompt; /reboot."""
import sys, time
S = "/tmp/claude-1000/s/352080694220/scratchpad/"
LOG = "/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-rowq.log"
tag = sys.argv[1]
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
        if pred(since()):
            return time.time()
        time.sleep(0.02)
    return None
send(["echo RUN " + tag,
      "load mmc 1:3 0x08300000 /usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/rk3566-radxa-zero-3w-aic8800ds2.dtb",
      "cp.b 0x1f00000 0x280000 0x8000", "mw.l 0x002807d0 0x7fff2076", "crc32 0x0a200000 265a90c0",
      "mw.l 0xfdd20108 0x000f0001", "mw.l 0xfdd20114 0x1f000100", "setenv bootargs print_tokens=1", "!rearm",
      "booti 0x00280000 0x0a200000:265a90c0 0x08300000"])
t0 = wait(lambda t: "Starting kernel" in t, 120)
t1 = wait(lambda t: "asm-llm> " in t or "trap:" in t, 240)
t = since()
if not t0 or not t1 or "trap:" in t:
    print(tag, "FAILED"); sys.exit(1)
print(tag, "Starting kernel to prompt: %.2f s" % (t1 - t0))
have = t.count("at the U-Boot prompt")
send(["!rearm", "!repl /reboot"])
r = wait(lambda t: t.count("at the U-Boot prompt") > have, 90)
print(tag, "rebooted to U-Boot" if r else "no U-Boot prompt after /reboot")
