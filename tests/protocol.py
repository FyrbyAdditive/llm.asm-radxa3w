#!/usr/bin/env python3
"""Test the LLM serial port (docs/DESIGN.md, section 9) on the image in QEMU.

The image is the BOARD=virt-llm build: QEMU's one UART is the LLM port, on a
Unix socket, driven by tools/llmserial.py. Checks, by name:

  ready      READY at power-on and after PING
  parity     the five reference prompts give the recorded bytes and counts
  turns      a follow-up continues the conversation; the reset flag ends it;
             max_tokens 0 is the boot default
  cancel     CANCEL during decode and during prefill
  errors     every way to earn BAD_FRAME, BAD_TYPE, BAD_BODY and BUSY
  resync     zeros, garbage, a cut frame, and every single-bit flip of a frame
  fuzz       random bytes, and random well-formed frames against a model of
             the protocol
  soak       1,000 requests; no framing error in either direction
  context    (own boot, ctx=128) BUSY while the console generates, the port
             taking the model over, CONTEXT_FULL, stop reason 3
  modes      (own boots) llm_port=text gives the console REPL on the port;
             llm_port=off leaves it silent

Usage: protocol.py --image build/virt-llm/image.img --model models/....asmbin
                   [--only name[,name]] [--a55] [--soak N]
       protocol.py --port /dev/ttyUSB1 [--baud N] [--only ...] [--soak N]

With --port the checks of the main boot run over a real wire, on a board that
is already at its prompt and was started with threads=4 max_tokens=5. The
power-on READY is not seen then; PING's stands in for it.
"""
import argparse
import json
import os
import random
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))
sys.path.insert(0, HERE)
import llmserial as L       # noqa: E402
import qemu                 # noqa: E402

LONG = "Tell me a long story about a dragon who learns to program computers."
# The port's received bytes come by an interrupt of a GICv3. The emulated
# Cortex-A55 is entered at EL2, as U-Boot enters the image on the board.
VIRT = "virt,gic-version=3"
VIRT_A55 = "virt,virtualization=on,gic-version=3"


class Machine:
    """The image in QEMU with its UART on a socket, and a client on it."""

    def __init__(self, args, bootargs):
        self.dir = tempfile.mkdtemp(prefix="llm-")
        path = os.path.join(self.dir, "s")
        accel = qemu.TCG if args.a55 else qemu.KVM
        self.q = subprocess.Popen(
            ["qemu-system-aarch64", "-M", VIRT_A55 if args.a55 else VIRT, *accel, "-smp", "4", "-m", "2G",
             "-display", "none", "-monitor", "none",
             "-chardev", f"socket,id=llm,path={path},server=on,wait=on", "-serial", "chardev:llm",
             "-kernel", args.image, "-initrd", args.model, "-append", bootargs],
            stdin=subprocess.DEVNULL)
        for _ in range(100):
            if os.path.exists(path):
                break
            time.sleep(0.05)
        self.llm = L.LLM("unix:" + path, timeout=600 if args.a55 else 120)

    def __enter__(self):
        return self.llm

    def __exit__(self, *exc):
        self.q.kill()
        self.q.wait()
        self.llm.link.close()


class Failed(Exception):
    pass


def need(cond, what):
    if not cond:
        raise Failed(what)


def replies(llm, until, timeout=None):
    """Frames up to and including the first of type `until`."""
    got = []
    while True:
        got.append(llm.recv(timeout))
        if got[-1][0] == until:
            return got


def settle(llm):
    """Flush the line and PING until READY comes back; the frames before it."""
    got = []
    for _ in range(5):
        llm.write(b"\0" + L.encode_frame(L.PING))
        try:
            got += replies(llm, L.READY, timeout=5)
            return got[:-1]
        except TimeoutError:
            pass
    raise Failed("no READY after a flush and PING")


def generate_body(text, flags=1, reserved=0, max_tokens=4, temp=0.0, top_p=0.95, seed=0):
    return struct.pack("<BBHffI", flags, reserved, max_tokens, temp, top_p, seed) + text


# --- checks on the main boot ---------------------------------------------------

def check_ready(llm, args, first):
    need(first == (1, 4, 2048), f"power-on READY is {first}")
    need(llm.ping() == first, "PING's READY differs")
    return "protocol 1, 4 threads, context 2048"


def check_parity(llm, args):
    prompts = json.load(open(os.path.join(qemu.EXPECTED, "MANIFEST.json")))["prompts"]
    if args.a55:
        prompts = prompts[1:2]
    for p in prompts:
        want = qemu.expected(p["name"])
        r = llm.generate(p["prompt"], max_tokens=p["max_tokens"], think=p["think"], reset=True)
        need(r.text + b"\n" == want["text"], f"{p['name']}: text differs")
        need(r.prompt_tokens == p["prompt_tokens"], f"{p['name']}: {r.prompt_tokens} prompt tokens")
        need(r.gen_tokens == p["gen_tokens"], f"{p['name']}: {r.gen_tokens} generated tokens")
        need(r.reason == (1 if r.gen_tokens == p["max_tokens"] else 0), f"{p['name']}: stop reason {r.reason}")
        need(r.position == r.prompt_tokens + r.gen_tokens + 2, f"{p['name']}: position {r.position}")
    return f"{len(prompts)} prompts match the recordings"


def check_turns(llm, args):
    a = llm.generate("What is 17 * 23?", max_tokens=24, reset=True)
    b = llm.generate("And 18 * 23?", max_tokens=24)
    need(b.position == a.position + b.prompt_tokens + b.gen_tokens + 2, "the follow-up did not continue")
    c = llm.generate("What is 17 * 23?", max_tokens=24, reset=True)
    need((c.text, c.position) == (a.text, a.position), "the reset flag did not start over")
    d = llm.generate(LONG, max_tokens=0, reset=True)
    need((d.gen_tokens, d.reason) == (5, 1), f"max_tokens 0 gave {d.gen_tokens} tokens, not the boot default 5")
    e = llm.generate(LONG, max_tokens=9, reset=True, temperature=0.8, top_p=0.9, seed=7)
    f = llm.generate(LONG, max_tokens=9, reset=True, temperature=0.8, top_p=0.9, seed=7)
    g = llm.generate(LONG, max_tokens=9, reset=True, temperature=0.8, top_p=0.9, seed=8)
    need(e.text == f.text, "the same seed gave different replies")
    need(e.text != g.text, "another seed gave the same reply")
    return "follow-up, reset, default max_tokens, seeded sampling"


def check_cancel(llm, args):
    seen = []

    def stop_at_3(body):
        seen.append(body)
        if len(seen) == 3:
            llm.cancel()
    r = llm.generate(LONG, max_tokens=400, reset=True, on_token=stop_at_3)
    need(r.reason == 2, f"decode: stop reason {r.reason}")
    need(3 <= r.gen_tokens < 60, f"decode: {r.gen_tokens} tokens after a cancel at 3")
    need(r.position == r.prompt_tokens + r.gen_tokens + 2, f"decode: position {r.position}")
    in_decode = r.gen_tokens
    before = llm.generate("Hello.", max_tokens=4, reset=True)

    text = ("the quick brown fox jumps over the lazy dog. " * 45)[:L.TEXT_MAX].encode()
    llm.write(L.encode_frame(L.GENERATE, generate_body(text, flags=0)) + L.encode_frame(L.CANCEL))
    r = llm.collect()
    need(r.reason == 2 and r.gen_tokens == 0 and r.text == b"", f"prefill: reason {r.reason}, {r.gen_tokens} tokens")
    need(r.position == before.position, f"prefill: position moved from {before.position} to {r.position}")
    need(r.prompt_tokens < 100, f"prefill: {r.prompt_tokens} tokens went in before the cancel")
    at_once = r.prompt_tokens
    llm.send(L.GENERATE, generate_body(text, flags=0))
    time.sleep(3.0 if args.a55 else 0.5)    # some of the prompt goes in first
    llm.cancel()
    r = llm.collect()
    need(r.reason == 2 and r.gen_tokens == 0 and r.text == b"", f"prefill: reason {r.reason}, {r.gen_tokens} tokens")
    need(r.position == before.position, f"prefill: position moved from {before.position} to {r.position}")
    need(0 < r.prompt_tokens < 400, f"prefill: cancelled after {r.prompt_tokens} prompt tokens")
    again = llm.generate("And again?", max_tokens=4)
    need(again.position == before.position + again.prompt_tokens + again.gen_tokens + 2,
         "the conversation did not survive a cancelled prompt")
    llm.cancel()                        # nothing to cancel: ignored
    need(settle(llm) == [], "CANCEL while idle was answered")
    return f"in decode after {in_decode} tokens; in prefill after {at_once} and {r.prompt_tokens} prompt tokens"


def check_errors(llm, args):
    def one(wire, code, what):
        llm.write(wire)
        got = settle(llm)
        need(got == [(L.ERROR, bytes([code]))], f"{what}: got {got}, want ERROR {code}")

    def cobs(msg):
        return L.cobs_encode(msg) + b"\0"

    def framed(msg):
        return cobs(msg + struct.pack("<I", L.zlib.crc32(msg)))

    ping = L.encode_frame(L.PING)
    one(cobs(bytes([L.PING]) + b"\x12\x34\x56\x78"), L.BAD_FRAME, "wrong CRC")
    one(b"\x09\x03\x01\x00", L.BAD_FRAME, "COBS code past the end")
    one(cobs(b"\x03\x01\x02\x03"), L.BAD_FRAME, "4 bytes")
    one(b"\x55" * 5000 + b"\0", L.BAD_FRAME, "5,000 bytes without a zero")
    one(framed(bytes([L.GENERATE]) + generate_body(b"a" * (L.TEXT_MAX + 1))), L.BAD_FRAME, "body of 2,044 bytes")
    for kind in (0x00, 0x04, 0x7f, L.READY, L.DONE, 0xff):
        one(L.encode_frame(kind), L.BAD_TYPE, f"type {kind:#x}")
    one(L.encode_frame(L.PING, b"x"), L.BAD_BODY, "PING with a body")
    one(L.encode_frame(L.GENERATE), L.BAD_BODY, "GENERATE without a body")
    one(L.encode_frame(L.GENERATE, generate_body(b"")), L.BAD_BODY, "GENERATE without text")
    one(L.encode_frame(L.GENERATE, generate_body(b"hi", flags=4)), L.BAD_BODY, "flag bit 2")
    one(L.encode_frame(L.GENERATE, generate_body(b"hi", flags=0x81)), L.BAD_BODY, "flag bit 7")
    one(L.encode_frame(L.GENERATE, generate_body(b"hi", reserved=1)), L.BAD_BODY, "reserved byte")

    # the largest request there is: accepted
    r = llm.generate("ab " * (L.TEXT_MAX // 3) + "c", max_tokens=1, reset=True)
    need(r.gen_tokens == 1, "the largest GENERATE was not served")

    # BUSY: anything but CANCEL during a generation is refused, and it goes on
    # (the largest, 2,059 bytes on the wire, arrives over many forward passes of a board)
    largest = L.encode_frame(L.GENERATE, generate_body(("ab " * (L.TEXT_MAX // 3) + "c").encode()))
    for what, wire in (("PING", ping), ("GENERATE", L.encode_frame(L.GENERATE, generate_body(b"hi"))),
                       ("the largest GENERATE", largest)):
        llm.send(L.GENERATE, generate_body(LONG.encode(), max_tokens=40))
        need(llm.recv()[0] == L.TOKEN, "no TOKEN")
        llm.write(wire)
        got = replies(llm, L.DONE)
        kinds = [k for k, _ in got if k != L.TOKEN]
        need(kinds == [L.ERROR, L.DONE] and (L.ERROR, bytes([L.BUSY])) in got, f"{what} during a generation: {kinds}")
        need(struct.unpack_from("<BxxxH", got[-1][1]) == (1, 40), f"{what}: the generation did not run on")
        need(settle(llm) == [], f"{what} during a generation: more than BUSY and DONE")
    return "5 bad frames, 6 bad types, 6 bad bodies, BUSY three times, largest request"


def check_resync(llm, args):
    need(settle(llm) == [], "unexpected frames")
    llm.write(b"\0" * 50)
    need(settle(llm) == [], "zeros were answered")
    bad = [(L.ERROR, bytes([L.BAD_FRAME]))]
    llm.write(bytes(range(1, 256)) + b"\0")
    need(settle(llm) == bad, "garbage: want one BAD_FRAME")
    ping = L.encode_frame(L.PING)
    llm.write(ping[:3] + ping)          # a frame cut short runs into the next
    need(replies(llm, L.ERROR, 5) == bad, "cut frame: want BAD_FRAME")
    need(settle(llm) == [], "cut frame: more than one answer")

    wire = L.encode_frame(L.GENERATE, generate_body(b"Hello there.", max_tokens=2))
    flips = 0
    for i in range(len(wire) * 8):
        hurt = bytearray(wire)
        hurt[i // 8] ^= 1 << (i % 8)
        llm.write(bytes(hurt))
        got = settle(llm)
        need(got and all(f == bad[0] for f in got), f"bit {i} flipped: got {got}")
        flips += 1
    llm.write(wire)
    r = llm.collect()
    need(r.gen_tokens == 2, "the intact frame was not served")
    return f"zeros, garbage, a cut frame, {flips} single-bit flips"


def check_fuzz(llm, args):
    rng = random.Random(20261201)
    rounds = 40 if args.a55 else 400
    for i in range(rounds):             # bytes: nothing but BAD_FRAME may come back
        n = rng.choice((1, 3, 8, 40, 300, 2500))
        junk = bytes(rng.choice((0, 0xff, 1, 2)) if rng.random() < 0.1 else rng.randrange(256)
                     for _ in range(rng.randrange(n + 1)))
        llm.write(junk)
        got = settle(llm)
        need(all(f == (L.ERROR, bytes([L.BAD_FRAME])) for f in got), f"junk round {i}: got {got}")

    served = 0
    for i in range(rounds):             # frames: the answer is known
        kind = rng.choice((0, 1, 1, 1, 1, 2, 3, 3, 4, 0x82, rng.randrange(256)))
        if kind == L.GENERATE:
            body = bytearray(rng.randbytes(16 + rng.choice((0, 1, 5, 30))))
            body[2:4] = struct.pack("<H", rng.randrange(1, 4))
            if rng.random() < 0.7:      # mostly a header that is allowed
                body[0:2] = bytes([rng.randrange(4), 0])
            if rng.random() < 0.5:      # and a sampler setting that is not wild
                body[4:12] = struct.pack("<ff", rng.choice((0.0, 0.7, 1e-30, 1e30)), rng.choice((0.0, 0.5, 1.0, 2.0)))
            body = bytes(body)
            ok = len(body) >= 17 and body[0] < 4 and body[1] == 0
            want = None if ok else L.BAD_BODY
        else:
            body = rng.randbytes(rng.choice((0, 0, 0, 1, 20)))
            want = {L.CANCEL: -1, L.PING: L.BAD_BODY if body else 0}.get(kind, L.BAD_TYPE)
        llm.send(kind, body)
        if want is None:                # a generation, or no room for one
            got = replies(llm, L.DONE) if (first := llm.recv())[0] == L.TOKEN else [first]
            if got[-1][0] == L.DONE:
                r = L.Result(got[-1][1], b"")
                need(r.gen_tokens <= 3 and r.reason in (0, 1), f"frame round {i}: {r.gen_tokens} tokens, reason {r.reason}")
                served += 1
            else:
                need(got == [(L.ERROR, bytes([L.CONTEXT_FULL]))], f"frame round {i}: got {got}")
                llm.generate("x", max_tokens=1, reset=True)
        elif want == 0:
            need(llm.recv()[0] == L.READY, f"frame round {i}: PING unanswered")
        elif want > 0:
            got = llm.recv()
            need(got == (L.ERROR, bytes([want])), f"frame round {i}: type {kind:#x}, {len(body)} bytes: got {got}, want ERROR {want}")
        need(settle(llm) == [], f"frame round {i}: extra frames")
    return f"{rounds} rounds of bytes, {rounds} of frames ({served} generations)"


def check_soak(llm, args):
    prompts = ["Hi.", "What is a byte?", "Name a colour.", "2 + 2 =", "Say yes.", "Привет!", "Define RAM.", "Why is the sky blue?"]
    first = {}
    n = 20 if args.a55 else args.soak
    t = time.time()
    for i in range(n):
        p = prompts[i % len(prompts)]
        fresh = i % 3 == 0
        r = llm.generate(p, max_tokens=4, reset=fresh)
        need(r.reason in (0, 1) and 1 <= r.gen_tokens <= 4, f"request {i}: reason {r.reason}, {r.gen_tokens} tokens")
        if fresh:
            need(first.setdefault(p, r.text) == r.text, f"request {i}: the reply to {p!r} changed")
        if i % 50 == 49:
            need(llm.ping()[0] == 1, f"request {i}: PING")
    need(settle(llm) == [], "frames left over")
    need(llm.framing_errors == 0, f"{llm.framing_errors} bad frames from the board")
    return f"{n} requests in {time.time() - t:.0f} s, no framing error"


# --- checks with their own boot ----------------------------------------------

def check_context(args):
    with Machine(args, f'ctx=128 max_tokens=100 prompt="{LONG}"') as llm:
        need(llm.ready() == (1, 4, 128), "power-on READY")
        llm.send(L.PING)                # the console is generating its boot prompt
        need(llm.recv() == (L.ERROR, bytes([L.BUSY])), "PING while the console generates: want BUSY")
        while True:
            llm.send(L.PING)
            if llm.recv()[0] == L.READY:
                break
        r = llm.generate("Hi.", max_tokens=4)       # no reset flag, yet a new conversation
        need(r.position == r.prompt_tokens + r.gen_tokens + 2, f"the port did not take the model over: position {r.position}")
        turns = 1
        try:
            while turns < 20:
                r = llm.generate("Hi.", max_tokens=4)
                turns += 1
            raise Failed("the context never filled")
        except L.ProtocolError as e:
            need(e.code == L.CONTEXT_FULL, f"want CONTEXT_FULL, got {e}")
        need(settle(llm) == [], "frames after CONTEXT_FULL")
        full_at = r.position
        r = llm.generate("Hi.", max_tokens=4, reset=True)
        need(r.position == r.prompt_tokens + r.gen_tokens + 2, "the reset flag did not make room")
        r = llm.generate(LONG, max_tokens=500, reset=True)
        need((r.reason, r.position) == (3, 128), f"want stop reason 3 at 128, got {r.reason} at {r.position}")
        try:
            llm.generate("Hi.", max_tokens=4)
            raise Failed("a request was served in a full context")
        except L.ProtocolError as e:
            need(e.code == L.CONTEXT_FULL, f"want CONTEXT_FULL, got {e}")
    return f"BUSY from the console's turn, takeover, CONTEXT_FULL after {turns} turns at {full_at}, stop reason 3"


def check_modes(args):
    p = json.load(open(os.path.join(qemu.EXPECTED, "MANIFEST.json")))["prompts"][1]
    accel = qemu.TCG if args.a55 else qemu.KVM
    virt = VIRT_A55 if args.a55 else VIRT
    out, _ = qemu.boot(args, virt, accel, 4, "llm_port=text print_tokens=1",
                       lines=[p["prompt"], "/halt"])
    got = qemu.turns(out)
    need(len(got) == 1 and not qemu.differs(got[0], qemu.expected(p["name"])), "llm_port=text: the typed prompt's reply differs")
    out, _ = qemu.boot(args, virt, accel, 4, f'llm_port=off prompt="{p["prompt"]}" max_tokens=4 shutdown=1')
    need(out == b"", f"llm_port=off: the port sent {len(out)} bytes")
    return "text: REPL on the port matches the recording; off: silent"


MAIN = [("ready", check_ready), ("parity", check_parity), ("turns", check_turns), ("cancel", check_cancel),
        ("errors", check_errors), ("resync", check_resync), ("fuzz", check_fuzz), ("soak", check_soak)]
OWN = [("context", check_context), ("modes", check_modes)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image")
    ap.add_argument("--model")
    ap.add_argument("--port", help="a board's LLM port, in place of QEMU")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--only", default="")
    ap.add_argument("--a55", action="store_true", help="emulated Cortex-A55 instead of KVM; shorter fuzz and soak")
    ap.add_argument("--soak", type=int, default=1000)
    args = ap.parse_args()
    if not args.port and not (args.image and args.model):
        ap.error("--image and --model, or --port")
    only = set(args.only.split(",")) - {""}
    failed = False

    def report(name, fn, *a):
        nonlocal failed
        t = time.time()
        try:
            note, ok = fn(*a), True
        except (Failed, L.ProtocolError, TimeoutError, IOError, EOFError) as e:
            note, ok = f"{type(e).__name__}: {e}", False
        failed |= not ok
        print(f"  {'ok  ' if ok else 'FAIL'}  {name:8s} {time.time() - t:6.1f} s  {note}", flush=True)
        return ok

    todo = [(n, f) for n, f in MAIN if not only or n in only]
    if todo:
        with (L.LLM(args.port, args.baud, timeout=120) if args.port else Machine(args, "max_tokens=5")) as llm:
            if args.port:
                settle(llm)
                first = llm.ping()
            else:
                first = llm.ready()
            for name, fn in todo:
                ok = report(name, fn, llm, args, *([first] if name == "ready" else []))
                if not ok:
                    try:
                        settle(llm)
                    except (Failed, TimeoutError, EOFError):
                        print("        the port no longer answers; stopping this boot")
                        break
    for name, fn in OWN:
        if not args.port and (not only or name in only):
            report(name, fn, args)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
