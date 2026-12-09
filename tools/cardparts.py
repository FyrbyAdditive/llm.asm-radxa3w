#!/usr/bin/env python3
"""cardparts.py: fetch what `make card` needs and this repository does not hold.

The RK3566 cannot start without its maker's boot loader, and U-Boot hands our
image the board's device tree. Both are Radxa's and Rockchip's, so they are not
in this repository: this takes them out of Radxa's own system image for the
board, which it downloads (1.4 GB) unless --image names a copy.

    out/loader-area.bin                       the image's first 32,768 sectors
    out/ddr-test/region-1332.bin              the loader's 120 sectors at 64, with
                                              the memory set up for 1332 MHz
                                              (docs/RADXA3W.md, "The memory clock")
    out/rk3566-radxa-zero-3w-aic8800ds2.dtb   the device tree, from its root file system

Every piece is checked against the sums of the ones the card was tested with.
Needs about 10 GB free while it runs; nothing here writes to a card.

usage: cardparts.py [--out DIR] [--image FILE.img.xz]
"""
import argparse
import hashlib
import lzma
import os
import shutil
import subprocess
import sys
import urllib.request
import zlib

NAME = "radxa-zero3_bookworm_kde_b1.output_512.img.xz"
URL = "https://github.com/radxa-build/radxa-zero3/releases/download/rsdk-b1/" + NAME
XZ_BYTES = 1454086428
XZ_SHA512 = ("6f9f67df6f997bef41aac2cc568ebb4b7820216be1256a49ce472cb877684c08"
             "ad793ff726da3155a02f0eab60b2b2c9318168b3cf8fab81849ae91e8724f10d")
SECTOR = 512
LOADER = 32768 * SECTOR                 # the loader area: everything before the first partition
LOADER_CRC = 0xad484dad
DDR, DDR_LEN = 64 * SECTOR, 120 * SECTOR
DDR_CRC, DDR_1332_CRC = 0x15387d33, 0x73f1e5f0
ROOT = 679936 * SECTOR                  # the image's root file system, ext4
DTB = "rk3566-radxa-zero-3w-aic8800ds2.dtb"
DTB_PATH = "/usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/" + DTB
DTB_SHA256 = "c48c04245869d6e8c1bc21608e450a209e08501bdfd8859277693a072de3ad9b"

# What Rockchip's ddrbin_tool.py changes in the loader's DDR block for
# lp4_freq = lp4x_freq = 1332: the two frequencies (1056 becomes 1332), the
# blob's build stamp, and the SHA-256 of the blob and of the block's header.
PATCH = (
    (0x0090, "a0a8f9e38461e2a75c23570f119ad92a0e009c319c0934b742deac36718807a5"),
    (0x0600, "e9f36846cb8e375eff2f3e645616694397b4e801508c458f86d3bcd48b2db73e"),
    (0xdcdc, "362f31322f30372d32333a30322e3038"),
    (0xe8c0, "3445"),
    (0xe914, "3445"),
)


def stop(text):
    sys.exit("cardparts: " + text)


def progress(what, done, total):
    sys.stderr.write("\r%s: %d of %d MB " % (what, done >> 20, total >> 20))
    sys.stderr.flush()


def download(path):
    part = path + ".part"
    have = os.path.getsize(part) if os.path.exists(part) else 0
    req = urllib.request.Request(URL, headers={"User-Agent": "cardparts", "Range": "bytes=%d-" % have})
    with urllib.request.urlopen(req) as r, open(part, "ab" if r.status == 206 else "wb") as f:
        if r.status != 206:
            have = 0
        while True:
            d = r.read(1 << 20)
            if not d:
                break
            f.write(d)
            have += len(d)
            progress("downloading Radxa's image", have, XZ_BYTES)
    sys.stderr.write("\n")
    os.rename(part, path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="build/parts")
    ap.add_argument("--image", help="a copy of " + NAME + ", if you have one")
    a = ap.parse_args()

    os.environ["PATH"] += os.pathsep + "/usr/sbin" + os.pathsep + "/sbin"
    if not shutil.which("debugfs"):
        stop("debugfs not found: install e2fsprogs")
    os.makedirs(os.path.join(a.out, "ddr-test"), exist_ok=True)
    if shutil.disk_usage(a.out).free < (10 << 30):
        stop("less than 10 GB free in " + a.out)

    xz = a.image or os.path.join(a.out, NAME)
    if not os.path.exists(xz):
        if a.image:
            stop("no such file: " + xz)
        download(xz)
    h, done = hashlib.sha512(), 0
    with open(xz, "rb") as f:
        while True:
            d = f.read(1 << 22)
            if not d:
                break
            h.update(d)
            done += len(d)
            progress("checking Radxa's image", done, XZ_BYTES)
    sys.stderr.write("\n")
    if h.hexdigest() != XZ_SHA512:
        stop(xz + " is not the image this was tested with (or the download is damaged): delete it and run again")

    # Unpack once: the loader area to keep, the root file system to a file for debugfs.
    root = os.path.join(a.out, "rootfs.tmp")
    loader, pos = bytearray(), 0
    with lzma.open(xz) as f, open(root, "wb") as r:
        while True:
            d = f.read(1 << 22)
            if not d:
                break
            if pos < LOADER:
                loader += d[:LOADER - pos]
            if pos + len(d) > ROOT:
                r.write(d[max(ROOT - pos, 0):])
            pos += len(d)
            progress("unpacking", pos, 8074662912)
    sys.stderr.write("\n")
    try:
        if zlib.crc32(loader) != LOADER_CRC:
            stop("the loader area is not the tested one")
        ddr = bytearray(loader[DDR:DDR + DDR_LEN])
        if zlib.crc32(ddr) != DDR_CRC:
            stop("the DDR block is not the tested one")
        for at, new in PATCH:
            ddr[at:at + len(new) // 2] = bytes.fromhex(new)
        if zlib.crc32(ddr) != DDR_1332_CRC:
            stop("the 1332 MHz DDR block did not come out as tested")

        dtb = os.path.join(a.out, DTB)
        if os.path.exists(dtb):
            os.remove(dtb)
        subprocess.run(["debugfs", "-R", "dump %s %s" % (DTB_PATH, dtb), root],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not os.path.exists(dtb) or hashlib.sha256(open(dtb, "rb").read()).hexdigest() != DTB_SHA256:
            stop("the device tree did not come out as tested")
        with open(os.path.join(a.out, "loader-area.bin"), "wb") as f:
            f.write(loader)
        with open(os.path.join(a.out, "ddr-test", "region-1332.bin"), "wb") as f:
            f.write(ddr)
    finally:
        os.remove(root)
    print("cardparts: the boot loader and the device tree are in %s, checked." % a.out)
    if not a.image:
        print("cardparts: %s is no longer needed; delete it to get 1.4 GB back." % xz)


if __name__ == "__main__":
    main()
