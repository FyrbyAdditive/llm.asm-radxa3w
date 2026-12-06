#!/usr/bin/env python3
"""Talk to llm.asm-radxa3w over its LLM serial port (docs/DESIGN.md, section 9).

    llmserial.py PORT ping
    llmserial.py PORT ask "What is a cache?"
    llmserial.py PORT chat
    llmserial.py PORT bench

PORT is a serial device such as /dev/ttyUSB0, or unix:PATH for a QEMU serial
port on a Unix socket. Options: --baud, --max-tokens, --temp, --top-p, --seed,
--think. In chat, /clear starts a new conversation and Ctrl-C stops a reply.

As a library:

    with LLM("/dev/ttyUSB0") as llm:
        r = llm.generate("Hello", on_token=lambda b: ...)
        r.text, r.reason, r.prompt_tokens, r.gen_tokens, r.position
"""
import argparse
import select
import socket
import struct
import sys
import time
import zlib

GENERATE, CANCEL, PING = 0x01, 0x02, 0x03
READY, TOKEN, DONE, ERROR = 0x81, 0x82, 0x83, 0x84
BAD_FRAME, BAD_TYPE, BAD_BODY, BUSY, CONTEXT_FULL = 1, 2, 3, 4, 5
ERRORS = {1: "BAD_FRAME", 2: "BAD_TYPE", 3: "BAD_BODY", 4: "BUSY", 5: "CONTEXT_FULL"}
REASONS = {0: "end of turn", 1: "max_tokens", 2: "cancelled", 3: "context full"}
BODY_MAX = 2043
TEXT_MAX = BODY_MAX - 16


def cobs_encode(data):
    out = bytearray()
    i = 0
    while True:
        j = i
        while j < len(data) and data[j] != 0 and j - i < 254:
            j += 1
        out.append(j - i + 1)
        out += data[i:j]
        if j == len(data):
            return bytes(out)
        i = j if j - i == 254 else j + 1


def cobs_decode(data):
    """The decoded bytes, or None if `data` is not a COBS encoding."""
    out = bytearray()
    i = 0
    while i < len(data):
        code = data[i]
        if code == 0 or i + code > len(data):
            return None
        out += data[i + 1:i + code]
        i += code
        if code != 0xFF and i < len(data):
            out.append(0)
    return bytes(out)


def encode_frame(kind, body=b""):
    msg = bytes([kind]) + body
    return cobs_encode(msg + struct.pack("<I", zlib.crc32(msg))) + b"\0"


def decode_frame(wire):
    """(type, body) from the bytes between two zeros, or None if they are not a frame."""
    msg = cobs_decode(wire)
    if msg is None or len(msg) < 5 or len(msg) > BODY_MAX + 5:
        return None
    if struct.unpack("<I", msg[-4:])[0] != zlib.crc32(msg[:-4]):
        return None
    return msg[0], msg[1:-4]


class ProtocolError(Exception):
    """The board answered with ERROR."""

    def __init__(self, code):
        super().__init__(ERRORS.get(code, f"error {code}"))
        self.code = code


class Result:
    """What DONE reports, and the reply's bytes."""

    def __init__(self, body, text):
        (self.reason, _, self.prompt_tokens, self.gen_tokens, self.position,
         self.prefill_ns, self.decode_ns) = struct.unpack("<BBHHHQQ", body)
        self.text = text

    @property
    def prefill_rate(self):
        return self.prompt_tokens * 1e9 / self.prefill_ns if self.prefill_ns else 0.0

    @property
    def decode_rate(self):
        # the first token comes from the prefill's logits: one pass fewer
        return (self.gen_tokens - 1) * 1e9 / self.decode_ns if self.decode_ns and self.gen_tokens > 1 else 0.0


class _Socket:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(path)

    def read(self, timeout):
        if not select.select([self.s], [], [], timeout)[0]:
            return b""
        data = self.s.recv(4096)
        if not data:
            raise EOFError("the port closed")
        return data

    def write(self, data):
        self.s.sendall(data)

    def close(self):
        self.s.close()


class _Serial:
    def __init__(self, device, baud):
        import serial
        self.s = serial.Serial(device, baud, timeout=0)

    def read(self, timeout):
        self.s.timeout = timeout
        data = self.s.read(1)
        return data + self.s.read(self.s.in_waiting) if data else b""

    def write(self, data):
        self.s.write(data)
        self.s.flush()

    def close(self):
        self.s.close()


class LLM:
    def __init__(self, port, baud=115200, timeout=300.0):
        self.link = _Socket(port[5:]) if port.startswith("unix:") else _Serial(port, baud)
        self.timeout = timeout
        self.buf = b""
        self.framing_errors = 0         # received frames that failed COBS, length or CRC

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.link.close()

    def write(self, data):
        self.link.write(data)

    def send(self, kind, body=b""):
        self.link.write(encode_frame(kind, body))

    def recv(self, timeout=None):
        """The next frame as (type, body). Raises TimeoutError."""
        end = time.monotonic() + (self.timeout if timeout is None else timeout)
        while True:
            while b"\0" in self.buf:
                wire, self.buf = self.buf.split(b"\0", 1)
                if not wire:
                    continue
                frame = decode_frame(wire)
                if frame:
                    return frame
                self.framing_errors += 1
            left = end - time.monotonic()
            if left <= 0:
                raise TimeoutError("no frame from the board")
            self.buf += self.link.read(left)

    def ready(self, timeout=None):
        """Wait for READY: (protocol version, threads, context length)."""
        kind, body = self.recv(timeout)
        if kind == ERROR:
            raise ProtocolError(body[0])
        if kind != READY or len(body) != 4:
            raise IOError(f"expected READY, got type {kind:#x}")
        return struct.unpack("<BBH", body)

    def ping(self, timeout=None):
        self.send(PING)
        return self.ready(timeout)

    def cancel(self):
        self.send(CANCEL)

    def generate(self, text, max_tokens=0, temperature=0.0, top_p=0.95, seed=0,
                 think=False, reset=False, on_token=None):
        """Send one GENERATE and collect its reply. `on_token` gets each
        token's bytes as they arrive, and may call cancel(). Returns a Result;
        raises ProtocolError if the board refuses the request."""
        if isinstance(text, str):
            text = text.encode()
        if not 1 <= len(text) <= TEXT_MAX:
            raise ValueError(f"text must be 1 to {TEXT_MAX} bytes")
        flags = (1 if reset else 0) | (2 if think else 0)
        self.send(GENERATE, struct.pack("<BBHffI", flags, 0, max_tokens, temperature, top_p, seed) + text)
        return self.collect(on_token)

    def collect(self, on_token=None):
        """The rest of a GENERATE's reply: TOKEN frames up to DONE."""
        out = bytearray()
        while True:
            kind, body = self.recv()
            if kind == TOKEN:
                out += body
                if on_token:
                    on_token(body)
            elif kind == DONE and len(body) == 24:
                return Result(body, bytes(out))
            elif kind == ERROR:
                raise ProtocolError(body[0])
            else:
                raise IOError(f"unexpected frame type {kind:#x}")


BENCH = "Explain how a CPU cache works in 3 concise sentences."


def show(body):
    sys.stdout.buffer.write(body)
    sys.stdout.buffer.flush()


def stats(r):
    print(f"\n[{REASONS.get(r.reason, r.reason)}] prefill {r.prompt_tokens} tok {r.prefill_rate:.2f} tok/s, "
          f"decode {r.gen_tokens} tok {r.decode_rate:.2f} tok/s, ctx {r.position}", file=sys.stderr)


def ask(llm, args, text, reset):
    """One request; a full context is retried once as a new conversation."""
    kw = dict(max_tokens=args.max_tokens, temperature=args.temp, top_p=args.top_p,
              seed=args.seed, think=args.think, on_token=show)
    try:
        try:
            return llm.generate(text, reset=reset, **kw)
        except ProtocolError as e:
            if e.code != CONTEXT_FULL:
                raise
            print("[context full: starting a new conversation]", file=sys.stderr)
            return llm.generate(text, reset=True, **kw)
    except KeyboardInterrupt:
        llm.cancel()
        return llm.collect(show)


def main():
    ap = argparse.ArgumentParser(description="Client for the llm.asm-radxa3w LLM serial port")
    ap.add_argument("port", help="serial device, or unix:PATH")
    ap.add_argument("command", choices=["ping", "ask", "chat", "bench"])
    ap.add_argument("text", nargs="?")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--max-tokens", type=int, default=0, help="0: the board's boot default")
    ap.add_argument("--temp", type=float, default=0.0, help="0: greedy")
    ap.add_argument("--top-p", type=float, default=0.95)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--think", action="store_true")
    args = ap.parse_args()

    with LLM(args.port, args.baud) as llm:
        llm.write(b"\0")                    # end whatever the line held
        version, threads, ctx = llm.ping(timeout=10)
        if args.command == "ping":
            print(f"READY: protocol {version}, {threads} threads, context {ctx}")
        elif args.command == "ask":
            if not args.text:
                ap.error("ask needs the text")
            stats(ask(llm, args, args.text, True))
        elif args.command == "bench":
            args.temp, args.think = 0.0, False
            args.max_tokens = args.max_tokens or 128
            stats(ask(llm, args, BENCH, True))
        else:
            reset = True
            while True:
                try:
                    line = input("> ").strip()
                except (EOFError, KeyboardInterrupt):
                    print()
                    break
                if line == "/clear":
                    reset = True
                elif line:
                    stats(ask(llm, args, line, reset))
                    reset = False


if __name__ == "__main__":
    try:
        main()
    except (ProtocolError, TimeoutError, IOError) as e:
        sys.exit(f"llmserial: {e}")
