#!/usr/bin/env python3
"""Bench console for the board's debug UART (1,500,000 baud).

Logs everything the board prints, can stop U-Boot's autoboot, and types the
lines appended to a command file. What is typed is checked against its echo:
at this baud rate over jumper wires, some characters come back wrong. A line
for U-Boot is sent whole; if its echo differs it is abandoned with Ctrl-C and
typed again one character at a time, each retyped until it comes back right.

usage: console.py PORT LOG CMDFILE [stop]

"stop" sends Ctrl-C from U-Boot's first banner until its prompt shows.
Command file lines: text to type, ended with Enter; "!repl text" types at our
image's asm-llm> prompt instead of U-Boot's; "!raw text" types without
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
banner = None                           # when U-Boot first showed
queue = []


tail = b""                              # the last bytes the board printed


def log(data):
    global tail
    out.write(data)
    tail = (tail + data)[-64:]


def note(text):
    out.write(b"\n[console.py: " + text.encode() + b"]\n")


def quiet(seconds=0.3):
    """Log what the board is still printing, until it has been silent."""
    end = time.time() + seconds
    while time.time() < end:
        d = s.read(4096)
        if d:
            log(d)
            end = time.time() + seconds


UBOOT, REPL = b"=> ", b"asm-llm> "


def at_prompt(prompt, seconds=900):
    """Log output until the board is silent at the prompt: the last command
    is done. Stray characters after the prompt are erased. (Never press Enter
    to ask for a prompt: at U-Boot's, an empty line repeats the last command;
    Ctrl-C gets a fresh one, which a logger that has seen nothing yet needs.)"""
    end = time.time() + seconds
    if not tail and prompt == UBOOT:
        s.write(b"\x03")
    while time.time() < end:
        d = s.read(4096)
        log(d)
        last = tail.rsplit(b"\n", 1)[-1]
        if last.startswith(prompt) and not d and not s.in_waiting:
            if len(last) > len(prompt):
                s.write(b"\b" * (len(last) - len(prompt)))
                time.sleep(0.1)
                log(s.read(4096))
            return
    note("no prompt")


def whole(line):
    """Send a line to U-Boot in one piece (its UART holds 64 bytes). True if
    the echo is the line; if not, the line is abandoned."""
    s.write(line)
    end, got = time.time() + 0.3, b""
    while time.time() < end and len(got) < len(line):
        d = s.read(len(line) - len(got))
        if d:
            got += d
            end = time.time() + 0.3
    log(got)
    if got == line:
        return True
    s.write(b"\x03")
    note("line echoed wrong")
    at_prompt(UBOOT)
    return False


def typed(line, prompt=UBOOT):
    """Type a line at the prompt: whole if it is for U-Boot and fits, else or
    if that fails one character at a time, each confirmed by its echo; a
    wrong one is erased and typed again."""
    bad = 0
    at_prompt(prompt)
    if prompt == UBOOT and 0 < len(line) <= 60 and whole(line):
        s.write(b"\r")
        return
    for c in line:
        for _ in range(8):
            s.write(bytes([c]))
            end, got = time.time() + 0.3, b""
            while time.time() < end and not got:
                got = s.read(1)
            if got:
                log(got)
            if got == bytes([c]):
                break
            bad += 1
            if got:
                s.write(b"\b")
                time.sleep(0.05)
                log(s.read(64))
        else:
            note("could not type %r" % chr(c))
            return
    if bad:
        note("%d characters retyped" % bad)
    s.write(b"\r")


while True:
    d = s.read(4096)
    if d:
        log(d)
        seen = (seen + d)[-4000:]
        if first is None:
            first = time.time()
            note("first bytes " + time.strftime("%H:%M:%S"))
    if first and not stopped and (banner or b"U-Boot" in seen):
        banner = banner or time.time()
        if seen.rstrip(b" ").endswith(b"=>") and time.time() - banner > 3:
            stopped = True
            note("at the U-Boot prompt")
        elif time.time() - banner > 40:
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
            first, stopped, seen, banner = None, False, b"", None
        elif line == b"!prompt":
            pass
        elif line.startswith(b"!repl "):
            typed(line[6:], REPL)
        elif line.startswith(b"!raw "):
            s.write(line[5:] + b"\r")
        else:
            typed(line)
