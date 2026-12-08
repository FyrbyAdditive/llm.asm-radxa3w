#!/usr/bin/env python3
"""mkup.py IMAGE ADDR OUT [BASE]: U-Boot lines that write IMAGE at ADDR, eight bytes a line, and sum it.
With BASE, the image already there: only the words that differ."""
import struct, sys, zlib
d = open(sys.argv[1], "rb").read()
d += b"\0" * (-len(d) % 8)
b = b""
if len(sys.argv) > 4:
    b = open(sys.argv[4], "rb").read()
    b += b"\0" * (-len(b) % 8)
a = int(sys.argv[2], 16)
n = 0
with open(sys.argv[3], "w") as f:
    for i in range(0, len(d), 8):
        if d[i:i + 8] != b[i:i + 8]:
            f.write("mw.q %x %x\n" % (a + i, struct.unpack_from("<Q", d, i)[0])); n += 1
    f.write("crc32 %x %x\n" % (a, len(d)))
print("%s: %d bytes, crc32 %08x, len 0x%x, %d words to write" % (sys.argv[1], len(d), zlib.crc32(d), len(d), n))
