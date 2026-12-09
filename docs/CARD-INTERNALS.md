# How the card is built

For engineers. The steps alone are in [CARD.md](CARD.md).

The card holds three things this repository does not: the model, the board's boot loader and its device tree. Each is fetched from its owner at a pinned version and checked. No card image is published, so nothing of anyone else's is redistributed from here.

## Pipeline

| Command | Fetches | Produces | Check |
| --- | --- | --- | --- |
| `make BOARD=radxa3w` | Nothing | `build/radxa3w/image.img`, 24,140 bytes | Every file assembled with GNU `as` and with clang; the build stops if the bytes differ |
| `make model` | `Qwen/Qwen3-0.6B` at revision `c1899de` from Hugging Face (1.5 GB); `alesha-pro/llm.asm` at `31ec3af` into `build/upstream` | `models/qwen3-0.6b-q8_0.asmbin`, 643,469,504 bytes | SHA-256 `14dc92c1...2796` (`MODEL_SHA` in the Makefile) |
| `make parts` | Radxa's image `radxa-zero3_bookworm_kde_b1.output_512.img.xz` (1.4 GB) | `build/parts/`: `loader-area.bin`, `ddr-test/region-1332.bin`, the device tree | SHA-512 of the download; CRC-32 or SHA-256 of each piece (constants at the top of `tools/cardparts.py`) |
| `make card` | Nothing | `build/card/llm-radxa3w.img`, 678,428,672 bytes | None of its own. Two builds give the same bytes |

`make card` builds the image itself, so the first row is not a separate step. Downloads resume. `RADXA_IMAGE=FILE` gives `make parts` a copy you already have; `CARD_REFS=DIR` gives `make card` another directory of parts.

**Model.** Upstream's `scripts/export_weights.py --scale-dtype fp16` turns the checkpoint into Q8_0 weights in upstream's `.asmbin` v2 form. The export is deterministic. It needs numpy.

**Parts.** `tools/cardparts.py` unpacks the image with Python's `lzma` and takes:

- `loader-area.bin`: the first 32,768 sectors, which hold Rockchip's DDR blob v1.23, U-Boot SPL, BL31 v1.45 and Radxa's U-Boot 2017.09.
- `ddr-test/region-1332.bin`: the 120 sectors at sector 64 with 78 bytes changed, the same bytes Rockchip's `ddrbin_tool.py` changes for 1332 MHz (the two frequencies, the build stamp, two SHA-256 sums). The table is `PATCH` in the tool.
- `rk3566-radxa-zero-3w-aic8800ds2.dtb`: read from the image's ext4 root with `debugfs`, without root or a mount. Kernel package 6.1.84-10-rk2410.

It needs 10 GB free while it runs.

**Host.** Developed on aarch64 Ubuntu 24.04 (binutils 2.42, clang 18.1.3). On another architecture `CROSS` defaults to `aarch64-linux-gnu-`. That path gives the same image on the aarch64 host; it has not been run on an x86-64 machine.

## Layout

| Where | What |
| --- | --- |
| Sector 1 | GPT, one partition, flagged bootable (attribute bit 2). Radxa's U-Boot looks in the flagged partition |
| Sectors 64 to 19589 | The boot loader from Radxa's image, with the 120 sectors at 64 replaced by the 1332 MHz DDR block |
| Sector 32768 | FAT32, 630 MiB, label `LLMASM`: `boot.scr`, `settings.txt`, `image.img`, `model.asmbin`, `rk3566-radxa-zero-3w.dtb`, `README.txt`, `LICENSE.txt` |

`tools/mkcard.py` writes the file: `sgdisk` for the table, `mkfs.vfat` for the empty file system, then the files itself, each in one run of clusters with fixed timestamps. It never writes to a device.

FAT because Radxa's U-Boot reads the model from it at 11.5 MiB/s (53 s). From ext4 it managed 4.2 MiB/s (147 s).

## Boot

1. The boot ROM loads the DDR blob and SPL from sector 64. SPL loads BL31 and U-Boot.
2. U-Boot runs `boot.scr`, which is `sdcard/boot.cmd` behind U-Boot's 64-byte script header.
3. The script imports `settings.txt` as `bootargs` (default `threads=4`), loads the model to `0x0a200000`, the image to `0x00280000` and the device tree to `0x08300000`, sets `vdd_cpu` to 1.025 V, and runs `booti` with the model as the initrd.
4. The image starts where a Linux kernel would: U-Boot enters it at EL2 with the device tree in `x0`.

U-Boot start to `Starting kernel ...` is 57 s. The prompt follows 4.5 s later.

A script and not `extlinux.conf`: this U-Boot cuts an entry's initrd size to nine characters, so the model's `0x265a90c0` arrived as `0x265a90c` and the image refused it.

## Settings outside Rockchip's figures

| Setting | Card | Rockchip | Set by |
| --- | --- | --- | --- |
| Memory clock | 1332 MHz | 1056 MHz | The patched DDR block |
| Cluster clock (SCLK) | The cores' 1416 MHz | Half the cores' PLL | The image |
| Core supply | 1.025 V | 1.025 V for the slowest chips at 1416 MHz. U-Boot leaves 1.000 V | `boot.scr` |

Chosen by Tim Ellis on 8 Dec 2026. Soaked on one board, whose chip is of the fastest of Rockchip's four grades. Inside Rockchip's figures the same board gave 79.7 and 10.3 tok/s against 96.7 and 13.2.

On another board:

- Memory that does not train at 1332 MHz: the card does not boot.
- A cluster clock that does not hold: wrong replies, or a hang.
- The way back is tag `card-stock`, the last commit on Rockchip's settings. The current tree has no switch for them.
- Rockchip asks 75 mV more on the cores below 0 °C. Nothing here does that, and nothing reads the temperature.

Nothing is written to the board. Without the card it is as it was.

## Limits

- Run on one board, the 8 GB one. The image stops with a message if it cannot find about 870 MiB free in one piece, which by the memory map is the case on 1 GB and 2 GB boards. 4 GB is untried.
- A board with a boot loader on eMMC may start from that. Untried: this board has no eMMC.
- Not run: the pipeline on an x86-64 host, a full download of either large file through these commands, any card writer but `dd`.

## Licences

| On the card | Whose | Terms |
| --- | --- | --- |
| `image.img` | This project and upstream | MIT, `LICENSE.txt` on the card |
| `model.asmbin` | Alibaba Cloud's Qwen team | Apache-2.0 |
| U-Boot and SPL, the device tree | Radxa | GPL-2.0 |
| DDR blob, BL31 | Rockchip | Binaries from `rkbin`, under its terms |

Read those terms before you hand a card or an image to anyone: GPL-2.0 asks that the source be offered with the binaries.
