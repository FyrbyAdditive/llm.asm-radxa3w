#!/usr/bin/env python3
"""Bench console for the board's debug UART (1,500,000 baud).

Logs everything the board prints, can stop U-Boot's autoboot, and types the
lines appended to a command file. Each typed character is checked against its
echo and retyped if it came back wrong: at this baud rate over jumper wires,
some do.

usage: console.py PORT LOG CMDFILE [stop]

"stop" sends Ctrl-C from the board's first byte until U-Boot's prompt shows.
Command file lines: text to type, ended with Enter; "!raw text" types without
checking echoes; "!rearm" stops the next autoboot; "!prompt" holds the lines
after it until U-Boot's prompt has shown.
"""
import os
import sys
import time

import serial

port, log, cmd = sys.argv[1:4]
s = serial.Serial(port, 1500000, timeout=0.02)
try:
    s.set_low_latency_mode(True)        # an FTDI adapter otherwise holds echoes for 16 ms
except (OSError, ValueError, NotImplementedError):
    pass
out = open(log, "ab", buffering=0)
open(cmd, "a").close()
pos = os.path.getsize(cmd)
seen, first, stopped = b"", None, len(sys.argv) < 5
queue = []


def note(text):
    out.write(b"\n[console.py: " + text.encode() + b"]\n")


def quiet(seconds=0.3):
    """Log what the board is still printing, until it has been silent."""
    end = time.time() + seconds
    while time.time() < end:
        d = s.read(4096)
        if d:
            out.write(d)
            end = time.time() + seconds


def at_prompt(seconds=600):
    """Log output until U-Boot's prompt ends it: the last command is done.
    While nothing comes, press Enter now and then, which also clears a line
    that holds stray characters."""
    tail, end, nudge = b"", time.time() + seconds, 0
    while time.time() < end:
        d = s.read(4096)
        out.write(d)
        tail = (tail + d)[-8:]
        if tail.endswith(b"=> ") and not s.in_waiting:
            return
        if d:
            nudge = time.time() + 2
        elif time.time() > nudge:
            s.write(b"\r")
            nudge = time.time() + 2
    note("no prompt")


def typed(line):
    """Type a line at U-Boot's prompt, one character at a time, each
    confirmed by its echo."""
    bad = 0
    at_prompt()
    for c in line:
        for _ in range(8):
            s.write(bytes([c]))
            end, got = time.time() + 0.3, b""
            while time.time() < end and not got:
                got = s.read(1)
            if got:
                out.write(got)
            if got == bytes([c]):
                break
            bad += 1
            if got:
                s.write(b"\b")
                time.sleep(0.05)
                out.write(s.read(64))
        else:
            note("could not type %r" % chr(c))
            return
    if bad:
        note("%d characters retyped" % bad)
    s.write(b"\r")


while True:
    d = s.read(4096)
    if d:
        out.write(d)
        seen = (seen + d)[-4000:]
        if first is None:
            first = time.time()
            note("first bytes " + time.strftime("%H:%M:%S"))
    if first and not stopped:
        if b"=> " in seen and time.time() - first > 3:
            stopped = True
            note("at the U-Boot prompt")
        elif time.time() - first > 40:
            stopped = True
            note("gave up stopping autoboot")
        else:
            s.write(b"\x03")
    if os.path.getsize(cmd) > pos:
        with open(cmd, "rb") as f:
            f.seek(pos)
            new = f.read()
            pos += len(new)
        queue += new.splitlines()
    while queue and not (queue[0] == b"!prompt" and not stopped):
        line = queue.pop(0)
        if line == b"!rearm":
            first, stopped, seen = None, False, b""
        elif line == b"!prompt":
            pass
        elif line.startswith(b"!raw "):
            s.write(line[5:] + b"\r")
        else:
            typed(line)
