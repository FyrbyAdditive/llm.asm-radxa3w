#!/usr/bin/env python3
"""Boot the image in QEMU and compare what it generates with the recorded replies
(tests/expected/rowq for the shipped image; --expected tests/expected/parity, the
oracle's, for the EXACT=1 image).

Each configuration is a machine (accelerator, entry level, cores) and a set of
checks:
  batch    one boot per parity prompt, given in bootargs with shutdown=1
  session  one boot, driven through the console: two reference prompts with
           /clear and /think between them, then a follow-up turn in the same
           conversation, then /halt
  errors   boots that must stop with a message: no model, and too little RAM

Usage: qemu.py --image build/virt/image.img --model models/....asmbin
               [--config name[,name]] [--list]
"""
import argparse
import json
import os
import re
import select
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
EXPECTED = os.path.join(HERE, "expected", "rowq")       # the shipped engine's replies; --expected for another set

KVM = ["-accel", "kvm", "-cpu", "host"]
TCG = ["-accel", "tcg,thread=multi", "-cpu", "cortex-a55"]
# name: (machine, accelerator, cores, checks, prompts for batch or None for all)
CONFIGS = {
    "kvm-el1-1":  ("virt", KVM, 1, ["batch"], None),
    "kvm-el1-4":  ("virt", KVM, 4, ["batch", "session", "errors"], None),
    "kvm-el1-7":  ("virt", KVM, 7, ["batch"], ["en-concise-64"]),
    "a55-el1-4":  ("virt", TCG, 4, ["batch"], None),
    "a55-el2-4":  ("virt,virtualization=on", TCG, 4, ["batch", "session"], None),
    "a55-el2-1":  ("virt,virtualization=on", TCG, 1, ["batch"], ["en-concise-64"]),
    "a55-el1-1":  ("virt", TCG, 1, ["batch"], ["en-concise-64"]),
}
DEFAULT = ["kvm-el1-1", "kvm-el1-4", "kvm-el1-7"]
PROMPT = b"asm-llm> "


def expected(name):
    return {
        "text": open(os.path.join(EXPECTED, name + ".txt"), "rb").read(),
        "prompt": open(os.path.join(EXPECTED, name + ".prompt_tok")).read().strip(),
        "gen": open(os.path.join(EXPECTED, name + ".gen_tok")).read().strip(),
    }


def boot(args, machine, accel, cores, bootargs, lines=(), timeout=3600, ram="2G", model=True, until=None):
    """Run QEMU to power-off. Each of `lines` is typed when the console next
    shows its prompt, as a person would. With `until`, stop as soon as the
    console has shown those bytes (for a boot that ends in a halt, not a
    power-off). Returns the console log and seconds."""
    cmd = ["qemu-system-aarch64", "-M", machine, *accel, "-smp", str(cores), "-m", ram,
           "-display", "none", "-serial", "stdio", "-monitor", "none",
           "-kernel", args.image, "-append", bootargs]
    if model:
        cmd += ["-initrd", args.model]
    t = time.time()
    q = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    out, todo, seen = b"", list(lines), 0
    while time.time() - t < timeout:
        if not select.select([q.stdout], [], [], 1.0)[0]:
            continue
        chunk = q.stdout.read(4096)
        if not chunk:
            break
        out += chunk
        if until and until in out:
            break
        if todo and out.count(PROMPT) > seen:
            seen = out.count(PROMPT)
            q.stdin.write(todo.pop(0).encode() + b"\r")
    q.kill()
    q.wait()
    return out.replace(b"\r", b""), time.time() - t


def turns(out):
    """Every generation in a console log: prompt tokens, reply bytes, generated tokens."""
    pat = re.compile(rb"PROMPT_TOKENS:([0-9,]*)\n(.*?)GEN_TOKENS:([0-9,]*)\n", re.S)
    return [{"prompt": m.group(1).decode(), "text": m.group(2), "gen": m.group(3).decode()}
            for m in pat.finditer(out)]


def differs(got, want):
    return [k for k in ("prompt", "text", "gen") if got[k] != want[k]]


def quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def main():
    global EXPECTED
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--config", default=",".join(DEFAULT))
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--expected", default=EXPECTED)
    args = ap.parse_args()
    if args.list:
        print("\n".join(CONFIGS))
        return
    EXPECTED = args.expected
    prompts = json.load(open(os.path.join(EXPECTED, "MANIFEST.json")))["prompts"]
    failed = False

    for name in args.config.split(","):
        machine, accel, cores, checks, only = CONFIGS[name]
        if "batch" in checks:
            for p in prompts:
                if only and p["name"] not in only:
                    continue
                bootargs = (f"prompt={quote(p['prompt'])} max_tokens={p['max_tokens']} "
                            f"think={int(p['think'])} print_tokens=1 shutdown=1")
                out, secs = boot(args, machine, accel, cores, bootargs)
                got = turns(out)
                online = re.search(rb"cores : (\d+) online of (\d+)", out)
                bad = differs(got[0], expected(p["name"])) if len(got) == 1 else ["no generation"]
                if not online or int(online.group(1)) != cores:
                    bad.append("cores online: " + (online.group(0).decode() if online else "?"))
                failed |= bool(bad)
                print(f"  {'FAIL' if bad else 'ok  '}  {name:10s} batch    {p['name']:16s} "
                      f"{secs:6.1f} s  {'differs: ' + ', '.join(bad) if bad else ''}", flush=True)
                if bad and len(got) != 1:
                    sys.stdout.write(out.decode(errors="replace")[-600:] + "\n")
        if "session" in checks:
            a, b = prompts[1], prompts[4]           # en-concise-64, think-mode-192
            script = [a["prompt"], "/clear", "/think", b["prompt"], "/nothink", "And 18 * 23?", "/halt"]
            out, secs = boot(args, machine, accel, cores, "max_tokens=192 print_tokens=1", lines=script)
            got = turns(out)
            bad = []
            if len(got) != 3:
                bad.append(f"{len(got)} generations, want 3")
            else:
                bad += ["turn 1: " + k for k in differs(got[0], expected(a["name"]))]
                bad += ["turn 2: " + k for k in differs(got[1], expected(b["name"]))]
                ctx = [int(m) for m in re.findall(rb"ctx=(\d+)/", out)]
                # turn 3 continues turn 2's conversation: its position must be past turn 2's
                if not (len(ctx) == 3 and ctx[2] > ctx[1] and got[2]["gen"]):
                    bad.append(f"turn 3 did not continue the conversation (ctx {ctx})")
            for need in (b"[chat] history cleared", b"[mode] think=1", b"[mode] think=0"):
                if need not in out:
                    bad.append("missing " + need.decode())
            failed |= bool(bad)
            print(f"  {'FAIL' if bad else 'ok  '}  {name:10s} session  3 turns, 4 commands  "
                  f"{secs:6.1f} s  {'; '.join(bad)}", flush=True)
            if bad:
                sys.stdout.write(out.decode(errors="replace")[-1500:] + "\n")
        if "errors" in checks:
            for what, kw, need in (("no model", {"model": False}, b"fatal: no model"),
                                   ("1 GiB of RAM", {"ram": "1G"}, b"fatal: not enough RAM")):
                out, secs = boot(args, machine, accel, cores, "", timeout=30, until=need, **kw)
                ok = need in out
                failed |= not ok
                print(f"  {'ok  ' if ok else 'FAIL'}  {name:10s} errors   {what:16s} {secs:6.1f} s  "
                      f"{'' if ok else 'no ' + need.decode()}", flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
