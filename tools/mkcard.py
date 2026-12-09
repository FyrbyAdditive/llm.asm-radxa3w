#!/usr/bin/env python3
"""mkcard.py: build the SD card image, as a file. Nothing here writes to a card.

The image holds what the RK3566 needs to reach our image and nothing else:

  sector 1         GPT, one partition
  sector 64        the board's boot loader as its maker ships it (Rockchip's DDR
                   set-up, U-Boot SPL, TF-A, U-Boot), copied from --loader; the
                   120 sectors at 64 are replaced with --ddr (docs/RADXA3W.md,
                   "The memory clock")
  sector 32768     a FAT32 partition, marked bootable for U-Boot:
                     boot.scr                 what U-Boot runs: --script, wrapped
                     settings.txt             the image's settings, for the script
                     image.img                this repository's image
                     model.asmbin             the model, loaded as the initrd
                     rk3566-radxa-zero-3w.dtb the device tree U-Boot hands over
                     README.txt
                     LICENSE.txt              the image's licence and copyright notices

The partition table is sgdisk's and the empty file system mkfs.vfat's; this
file adds the files to it, each in one run of clusters, with long names.

usage: mkcard.py --out FILE --loader FILE [--ddr FILE] --image FILE --model FILE
                 --dtb FILE --script FILE --settings FILE --readme FILE --licence FILE
"""
import argparse
import os
import struct
import subprocess
import sys
import zlib

SECTOR = 512
PART = 32768                    # first sector of the partition; the loader ends below it
LOADER = 64                     # first sector the boot ROM reads
SPC = 8                         # sectors per cluster
STAMP = (((2026 - 1980) << 9) | (12 << 5) | 8, 0)      # date and time of every entry


def short_sum(name11):
    s = 0
    for c in name11:
        s = (((s & 1) << 7) + (s >> 1) + c) & 0xff
    return s


def entries(name, n, attr, cluster, size):
    """The directory entries of one file: its long name, then an 8.3 alias."""
    base, _, ext = name.rpartition(".") if "." in name else (name, "", "")
    alias = (base.upper().replace(".", "")[:6] + "~%d" % n).ljust(8) + ext.upper()[:3].ljust(3)
    alias = alias.encode("ascii")
    u = name.encode("utf-16le") + b"\0\0"
    u += b"\xff" * (-len(u) % 26)
    parts = [u[i:i + 26] for i in range(0, len(u), 26)]
    out = b""
    for i in range(len(parts), 0, -1):
        p = parts[i - 1]
        out += struct.pack("<B10sBBB12sH4s", i | (0x40 if i == len(parts) else 0), p[:10], 0x0f, 0,
                           short_sum(alias), p[10:22], 0, p[22:26])
    out += struct.pack("<11sBBBHHHHHHHI", alias, attr, 0, 0, STAMP[1], STAMP[0], STAMP[0], cluster >> 16,
                       STAMP[1], STAMP[0], cluster & 0xffff, size)
    return out


def uboot_script(text):
    """A U-Boot script image: the legacy 64-byte header, as mkimage -T script writes it."""
    data = struct.pack(">II", len(text), 0) + text
    head = struct.pack(">7I4B32s", 0x27051956, 0, 0, len(data), 0, 0, zlib.crc32(data), 5, 22, 6, 0, b"llm.asm-radxa3w")
    return head[:4] + struct.pack(">I", zlib.crc32(head)) + head[8:] + data


class Fat:
    def __init__(self, f, base):
        self.f, self.base = f, base
        b = self.read(0, 1)
        assert struct.unpack_from("<H", b, 11)[0] == SECTOR and b[13] == SPC and b[16] == 2
        self.reserved, self.fatsz = struct.unpack_from("<H", b, 14)[0], struct.unpack_from("<I", b, 36)[0]
        self.total, self.root = struct.unpack_from("<I", b, 32)[0], struct.unpack_from("<I", b, 44)[0]
        self.fsinfo = struct.unpack_from("<H", b, 48)[0]
        self.data = self.reserved + 2 * self.fatsz
        self.clusters = (self.total - self.data) // SPC
        assert self.clusters >= 65525, "too small to be FAT32"
        self.next, self.count = 3, 0

    def read(self, sector, n):
        self.f.seek((self.base + sector) * SECTOR)
        return self.f.read(n * SECTOR)

    def write(self, sector, data):
        self.f.seek((self.base + sector) * SECTOR)
        self.f.write(data)

    def at(self, cluster):
        return self.data + (cluster - 2) * SPC

    def alloc(self, nbytes):
        """One run of clusters for nbytes; returns the first."""
        n = max(1, -(-nbytes // (SPC * SECTOR)))
        first = self.next
        assert first + n <= self.clusters + 2, "the partition is too small"
        chain = b"".join(struct.pack("<I", c + 1) for c in range(first, first + n - 1)) + struct.pack("<I", 0x0fffffff)
        for fat in range(2):
            self.f.seek((self.base + self.reserved + fat * self.fatsz) * SECTOR + first * 4)
            self.f.write(chain)
        self.next += n
        return first, n

    def put(self, directory, name, data=None, path=None):
        """A file from bytes or from a path, or with neither a directory; returns its first cluster."""
        size = len(data) if data is not None else os.path.getsize(path) if path else 0
        first, n = self.alloc(size)
        if path:
            self.f.seek((self.base + self.at(first)) * SECTOR)
            with open(path, "rb") as src:
                while True:
                    blk = src.read(1 << 22)
                    if not blk:
                        break
                    self.f.write(blk)
        elif data is not None:
            self.write(self.at(first), data)
        else:                                   # a directory: "." and ".."
            up = 0 if directory == self.root else directory
            dot = struct.pack("<11sBBBHHHHHHHI", b".".ljust(11), 0x10, 0, 0, STAMP[1], STAMP[0], STAMP[0], first >> 16,
                              STAMP[1], STAMP[0], first & 0xffff, 0)
            dot += struct.pack("<11sBBBHHHHHHHI", b"..".ljust(11), 0x10, 0, 0, STAMP[1], STAMP[0], STAMP[0], up >> 16,
                               STAMP[1], STAMP[0], up & 0xffff, 0)
            self.write(self.at(first), dot.ljust(SPC * SECTOR, b"\0"))
        self.count += 1
        d = bytearray(self.read(self.at(directory), SPC))
        free = next(i for i in range(0, len(d), 32) if d[i] == 0)
        e = entries(name, self.count, 0x20 if (data is not None or path) else 0x10, first, size)
        assert free + len(e) + 32 <= len(d), "the directory is full"
        d[free:free + len(e)] = e
        self.write(self.at(directory), bytes(d))
        return first

    def close(self):
        info = bytearray(self.read(self.fsinfo, 1))
        struct.pack_into("<II", info, 488, self.clusters - (self.next - 2), self.next)
        self.write(self.fsinfo, bytes(info))
        self.write(self.fsinfo + 6, bytes(info))        # the copy beside the spare boot sector


def main():
    ap = argparse.ArgumentParser()
    for a in ("out", "loader", "image", "model", "dtb", "script", "settings", "readme", "licence"):
        ap.add_argument("--" + a, required=True)
    ap.add_argument("--ddr")
    a = ap.parse_args()

    loader = open(a.loader, "rb").read()
    assert len(loader) == PART * SECTOR and loader[LOADER * SECTOR:][:4] == b"RKNS", "not a loader area"
    if a.ddr:
        ddr = open(a.ddr, "rb").read()
        assert ddr[:4] == b"RKNS" and len(ddr) == 120 * SECTOR, "not a 120-sector loader block"
        loader = loader[:LOADER * SECTOR] + ddr + loader[LOADER * SECTOR + len(ddr):]

    files = [a.script, a.settings, a.image, a.model, a.dtb, a.readme, a.licence]
    need = sum(-(-os.path.getsize(p) // 4096) * 4096 for p in files) + (16 << 20)
    part = max(-(-need // (1 << 20)), 300) << 20                # whole MiB, and enough clusters for FAT32
    total = PART * SECTOR + part + (1 << 20)                    # room for the table's second copy

    if os.path.exists(a.out):
        os.remove(a.out)
    with open(a.out, "wb") as f:
        f.truncate(total)
    os.environ["PATH"] += os.pathsep + "/usr/sbin" + os.pathsep + "/sbin"        # where sgdisk and mkfs.vfat live
    run = lambda *c: subprocess.run(c, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    run("sgdisk", "-a", "1", "-n", "1:%d:%d" % (PART, PART + part // SECTOR - 1), "-t", "1:0700", "-c", "1:llm",
        "-A", "1:set:2", "-U", "6c6c6d2e-6173-6d2d-7261-647861337700", "-u", "1:6c6c6d2e-6173-6d2d-7261-647861337701", a.out)
    run("mkfs.vfat", "-F", "32", "-S", str(SECTOR), "-s", str(SPC), "-h", str(PART), "-n", "LLMASM", "-i", "4C4C4D41", "--invariant",
        "--offset=%d" % PART, a.out, str(part // 1024))
    with open(a.out, "r+b") as f:
        f.seek(LOADER * SECTOR)
        f.write(loader[LOADER * SECTOR:])
        fat = Fat(f, PART)
        fat.put(fat.root, "boot.scr", data=uboot_script(open(a.script, "rb").read()))
        fat.put(fat.root, "settings.txt", data=open(a.settings, "rb").read())
        fat.put(fat.root, "image.img", data=open(a.image, "rb").read())
        fat.put(fat.root, "rk3566-radxa-zero-3w.dtb", data=open(a.dtb, "rb").read())
        fat.put(fat.root, "README.txt", data=open(a.readme, "rb").read())
        fat.put(fat.root, "LICENSE.txt", data=open(a.licence, "rb").read())
        fat.put(fat.root, "model.asmbin", path=a.model)
        fat.close()
    print("%s: %d bytes, partition of %d MiB at sector %d" % (a.out, total, part >> 20, PART))


if __name__ == "__main__":
    sys.exit(main())
