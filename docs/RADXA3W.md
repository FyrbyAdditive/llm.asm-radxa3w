# llm.asm-radxa3w: Qwen3-0.6B on a bare Radxa ZERO 3W, in 24 KB of A64 assembly

An SD card that boots a Radxa ZERO 3W (Rockchip RK3566, four Cortex-A55 cores) straight into a chat with **Qwen/Qwen3-0.6B**. There is **no operating system on it: no Linux, no C, no libc**. It is a port of [alesha-pro/llm.asm, 02-baremetal-os](https://github.com/alesha-pro/llm.asm/tree/main/02-baremetal-os), by Alexey Fateev, to this board, by way of the A64 engine in [jpr5/llm.asm](https://github.com/jpr5/llm.asm), by Jordan Ritter. MIT licence: `LICENSE` carries this project's copyright notice and upstream's, and `NOTICE` says what came from where.

- **24,140 bytes** of code and constants in the image, with 2.07 MiB of zeroed data beside them. Per file under [Size](#size).
- **96.7 tok/s** reading a 25-token prompt and **13.2 tok/s** writing the reply, on the four cores and the RK3566's NPU. llama.cpp under Radxa's Linux on the same board and model gave 37.2 and 6.4.
- **About a minute** from power-on to the `asm-llm>` prompt, nearly all of it the boot loader reading the 614 MiB model from the card.
- **Two ways in**: a chat prompt on the debug serial port, and a second serial port that carries a framed protocol for programs, with a Python client.
- **Checked against a reference engine.** The verification build gives jpr5/llm.asm's output byte for byte on upstream's five parity prompts, in QEMU and on the board. The shipped image rounds the layers' weights a second time for speed (design decision D11), so its replies are its own, and are compared with recordings of that arithmetic.

Three things to know before anything else:

- Everything here has run on **one board**, the 8 GB one.
- The card runs the memory, and the path the cores read it through, **faster than Rockchip specifies** for this chip. That was soaked on the one board. See [The card](#the-card).
- The board's boot loader on the card is Radxa's and Rockchip's, not ours. The image starts where a Linux kernel would.

Other documents: `docs/PLAN.md` is the plan and the eight design rules; `docs/DESIGN.md` is the design, the decisions D1 to D13 and the protocol's bytes; the [Log](#log) at the end of this file is what was done and measured, day by day, each entry naming its serial log under `tests/logs/`.

## What you need

For the board:

- A Radxa ZERO 3W with 8 GB of memory. 1 GB and 2 GB boards have no room for the model and its working memory; the image says so and stops. 4 GB is untried.
- A microSD card of 1 GB or more.
- A 3.3 V USB serial adapter that does 1,500,000 baud (an FTDI FT232R does). There is no screen output: everything is on the serial console. A second adapter, at 115200 baud, if the port for programs is wanted at the same time.
- A heatsink. The cores run at full load and nothing reads the temperature.

For building:

- An aarch64 Linux host. The Makefile uses the host's own `as`, `ld` and `objcopy`; `CROSS=` names others, which is enough to build the image and the card on another architecture, untried on one. The QEMU targets use KVM. Built with GNU binutils 2.42, clang 18.1.3 and QEMU 8.2.2 on Ubuntu 24.04.

  ```bash
  sudo apt install git make binutils clang qemu-system-arm qemu-user python3-numpy python3-serial curl xz-utils gdisk dosfstools e2fsprogs
  ```

- The model, `models/qwen3-0.6b-q8_0.asmbin`: Qwen3-0.6B, Q8_0, in upstream's `.asmbin` v2 form (FP16 scales), 614 MiB. It is not in this repository. `make model` fetches the checkpoint from Hugging Face (1.5 GB, at a fixed revision), runs upstream's exporter on it (cloned into `build/upstream` at a fixed commit; it needs numpy) and checks the result: SHA-256 `14dc92c18dfd4182be6627558f716b9e7c5ebf9bc657b0ff700304e5a6502796`. The export gives the same bytes every time, and the recorded replies in `tests/expected/` belong to them.
- For `make card` only: the board's boot loader and device tree, which are not in this repository either. `make parts` fetches them. See [The card](#the-card).

Someone who only wants a working card should follow [CARD.md](CARD.md), which is these steps one at a time.

## Build

```bash
make BOARD=radxa3w          # the board's image, build/radxa3w/image.img
make BOARD=radxa3w size     # its bytes, per file
make                        # the same program for QEMU's virt machine, build/virt/image.img
```

`make BOARD=radxa3w` ends with:

```text
24140 build/radxa3w/image.img
```

Every file is assembled twice, with GNU `as` and with clang, and the build stops if the two give different bytes. On a machine that is not arm64, `CROSS=aarch64-linux-gnu-` names the cross binutils; that has been tried only with those names on an arm64 machine, where it gives the same image. The tests need arm64. The image is one flat binary with an arm64 Linux Image header and no relocations.

Building needs nothing but the tools. The tests need more: the model (`make model`), and for `make test` the kernel test vectors, 58 files recorded from the reference engine (jpr5/llm.asm, exact build) that are not in the repository; `tests/expected/kernels/MANIFEST.json` holds their hashes. A fresh clone therefore builds the image and the card and runs `make test-qemu` and `make test-serial`, but stops in `make test` until those vectors are recorded again.

| Variable | Values | What it builds |
| --- | --- | --- |
| `BOARD` | `virt` (default) | The image for QEMU's `virt` machine: console on its one UART, no NPU |
| | `virt-llm` | The same with that UART as the port for programs; the protocol tests run on it |
| | `radxa3w` | The board's image |
| `EXACT` | `1` | The verification build: upstream's arithmetic throughout, which matches the reference engine. Slower; never on a card |
| `NPU_CHECK` | `1` | With `BOARD=radxa3w`: the cores compute every row as well, and each of the NPU's results is compared with theirs; `/bench` prints the counts |

## Run it in QEMU

```bash
make run
make run ARGS='prompt="Explain how a CPU cache works in 3 concise sentences." max_tokens=64 shutdown=1'
```

The first is a chat at `asm-llm>` under KVM with four cores; Ctrl-A X leaves QEMU. The second runs one prompt and powers off:

```text
==============================================================
  llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly
  cores : 4 online of 4
  arena : 1305 MiB
  model : 613 MiB, 28 layers, ctx=2048
==============================================================
A CPU cache is a small amount of memory used to store frequently used data and instructions to reduce the number of times the CPU has to fetch them from main memory. It helps improve performance by minimizing the time the CPU spends retrieving data.
[prefill] 25 tok in 47.10 ms (530.83 tok/s)
[decode]  47 tok in 560.06 ms (82.13 tok/s, cores=4) ctx=74/2048
```

Those rates are the development machine's (Cortex-X925 cores), not the board's.

The port for programs, in QEMU, is a Unix socket:

```bash
make BOARD=virt-llm
qemu-system-aarch64 -M virt,gic-version=3 -accel kvm -cpu host -smp 4 -m 2G -display none \
  -kernel build/virt-llm/image.img -initrd models/qwen3-0.6b-q8_0.asmbin \
  -serial unix:/tmp/llm.sock,server=on,wait=off &
python3 tools/llmserial.py unix:/tmp/llm.sock chat
```

`gic-version=3` is needed: the port's received bytes come by an interrupt, and the image drives a GICv3, which is what the board has.

## Run it on the board

### The card

`make card` builds `build/card/llm-radxa3w.img`, 647 MiB: an SD card as a file, with no operating system on it. Written to a card, it takes a Radxa ZERO 3W from power-on to the `asm-llm>` prompt.

| Where | What | Whose |
| --- | --- | --- |
| Sector 1 | GPT with one partition, marked bootable (attribute bit 2), which is how Radxa's U-Boot picks the partition to look in | `sgdisk` |
| Sectors 64 to 19589 | The board's boot loader exactly as in Radxa's image `radxa-zero3_bookworm_kde_b1`, except the 120 sectors at 64, which are the block that trains the memory at 1332 MHz ("The memory clock" in the log) | Rockchip's DDR blob v1.23 and BL31 v1.45 (binaries from `rkbin`); Radxa's U-Boot 2017.09 with its SPL (GPL-2.0) |
| Sector 32768, FAT32, 630 MiB, label `LLMASM` | `boot.scr`, `settings.txt`, `image.img`, `model.asmbin`, `rk3566-radxa-zero-3w.dtb`, `README.txt`, `LICENSE.txt` | Ours (`sdcard/`, `build/radxa3w/image.img`, `LICENSE`, which carries upstream's copyright notice with ours); the model is Qwen3-0.6B (Apache-2.0) in upstream's `.asmbin` form; the device tree is from Radxa's kernel package 6.1.84-10-rk2410 (GPL-2.0) |

`tools/mkcard.py` puts it together and writes only that file. The boot loader and the device tree are not in this repository. `make parts` (`tools/cardparts.py`) downloads Radxa's image for the board, 1.4 GB, checks its SHA-512, and takes them out of it into `build/parts`: `loader-area.bin` (the image's first 32,768 sectors), `ddr-test/region-1332.bin` (the loader's DDR block with the 78 bytes changed that set 1332 MHz) and the device tree, each checked against the sums of the pieces the card was tested with. `CARD_REFS` names another directory that has them. No card image is published: whoever wants a card builds it, so that nobody else's binaries are redistributed from here ([CARD.md](CARD.md) is the step-by-step). FAT, because Radxa's U-Boot reads the model from it at 11.5 MiB/s, 53 s, where it read it from the Linux card's ext4 at 4.2 MiB/s, 147 s. Two builds give the same bytes.

Writing it to a card erases the card, and is done by a person:

```bash
sudo dd if=build/card/llm-radxa3w.img of=/dev/sdX bs=4M conv=fsync    # sdX: the card, and nothing else
```

or with any card-writing program. `sdcard/README.txt`, which is also on the card, is the guide for whoever is handed one.

*How it boots.* U-Boot finds `boot.scr` on the flagged partition and runs it. The script is `sdcard/boot.cmd` behind U-Boot's 64-byte script header, which `mkcard.py` writes. It reads `settings.txt` (one line, `bootargs=` and the image's settings; without the file, `threads=4`), the model, the image and the device tree, sets the cores' supply to 1.025 V with U-Boot's `regulator` command, and starts the image with `booti`, the model as the initrd. It is a script and not the `extlinux.conf` the plan named (R1) because Radxa's U-Boot cuts an `extlinux.conf` entry's initrd size to nine characters, which loses the last digit of any size of 256 MiB or more: the image was handed `0x265a90c` for the model's `0x265a90c0` and refused it.

*Fast settings, by decision.* Tim Ellis chose on 8 Dec 2026 ("fast obviously") that the card carries this unit's fast settings and not the ones Rockchip gives every chip: the memory at 1332 MHz from the changed set-up block, and the cluster's clock undivided at the cores' 1416 MHz. Both are outside Rockchip's settings and were soaked on one board, of the fastest of the four grades Rockchip sorts chips into. The settings inside Rockchip's figures were built, booted and measured first (commit `3718c13`): 79.7 and 10.28 tok/s against 96.7 and 13.2. The 1.025 V on the cores stays from that work: it is Rockchip's figure for the slowest chips at 1416 MHz, where U-Boot leaves 1.000 V.

To know before handing a card on:

- It carries other people's binaries (the table). U-Boot's and the device tree's licence asks for the source to be offered with them; Rockchip's two binaries come under the terms in `rkbin`. That is why no card image is published from this repository (Tim Ellis, 9 Dec 2026): read those terms before giving anyone a card or an image.
- It has run on one board, and its memory clock and cluster clock are that board's (above). On a board where the memory does not train at 1332 MHz the card does not boot; where the cluster's clock does not hold, replies go wrong or the board hangs. The way back is tag `card-stock` (commit `3718c13`): `make card` there builds the card on Rockchip's settings. Rockchip's table asks 75 mV more on the cores below 0 °C, which nothing here does, and nothing reads the temperature.
- A board with a boot loader on its eMMC may start from that and not from the card's. Untried: this board has no eMMC.
- Only the 8 GB board has run it. The image stops with a message where it does not find about 870 MiB free in one piece; going by the memory map that is the case on 1 GB and 2 GB boards, and the 4 GB board is untried.
- The plan's M9 said to package the card's files without the model. This image has the model in it, as asked for on 8 Dec 2026 ("so others can plug and play with the card").

### Wiring

Both ports are on the 40-pin header, at 3.3 V. Leave the adapters' power pins unconnected.

| Pin | On the board | To the adapter's | Port |
| --- | --- | --- | --- |
| 6 | Ground | GND | Both |
| 8 | UART2 transmit | RX | Console: 1,500,000 baud, 8N1, no flow control |
| 10 | UART2 receive | TX | Console |
| 16 | UART4 receive | TX | For programs: 115200 baud, 8N1, no flow control |
| 18 | UART4 transmit | RX | For programs |

If the board does not start (its green light stays off), take the adapter's wires off the header and plug the power in again: an adapter can feed the board through its pins and keep it from starting. The image takes pins 16 and 18 for UART4 at every boot; `llm_port=off` in `settings.txt` leaves them alone.

### First boot

Card in, console adapter connected (`picocom -b 1500000 /dev/ttyUSB0`), power on. The boot loader prints for a few seconds, then reads the model for about a minute and starts the image:

```text
==============================================================
  llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly
  cores : 4 online of 4
  arena : 4096 MiB
  model : 613 MiB, 28 layers, ctx=2048
==============================================================

asm-llm> /bench
A CPU cache is a small amount of memory used to store frequently used data and instructions to reduce the number of times the CPU has to fetch them from main memory. It helps improve performance by minimizing the time the CPU spends retrieving data.
[prefill] 25 tok in 258.62 ms (96.67 tok/s)
[decode]  47 tok in 3483.95 ms (13.20 tok/s, cores=4) ctx=74/2048
```

That is the board's own output, from `tests/logs/2026-12-09-npu-check.log`. U-Boot hands over 57 s after it starts, and the banner and the prompt show 4.5 s after that: the time the image takes to make its two extra copies of the layers' weights, for the cores and for the NPU.

## The console

A chat with a memory: each turn is added to the conversation, and only the new text is read. After each reply two lines give the prompt's and the reply's speed and how much of the context is used (`ctx=74/2048`). When the next prompt would not leave 64 positions free, the console says `[chat] context full, starting over` and starts a new conversation.

Type a message and press Enter, or a command:

| Command | What it does |
| --- | --- |
| `/clear`, `/new`, `/reset` | Start a new conversation |
| `/think` | Let the model reason in `<think>...</think>` before it answers |
| `/nothink` | Turn that off (the default) |
| `/bench` | Start a new conversation and run a fixed prompt: "Explain how a CPU cache works in 3 concise sentences." |
| `/reboot` | Restart through the firmware. On the board the card boots again |
| `/halt` | Stop. After it, it is safe to cut the power |
| `/help` | List the commands |

Upstream's `/more` and its reset by Ctrl-R or a serial break are not here: a reply cut at `max_tokens` is closed, and the conversation goes on from there.

### Settings

Settings are words of `key=value` on the image's command line. On the card that is the one line of `settings.txt`, after `bootargs=`; in QEMU it is `ARGS='...'` to `make run`. Words the image does not know are ignored.

| Setting | Default | Meaning |
| --- | --- | --- |
| `prompt="..."` | none | Run this prompt at boot. The conversation then continues at `asm-llm>` |
| `max_tokens=N` | 128 | The most tokens in one reply |
| `ctx=N` | 2048 | Context length, in tokens |
| `threads=N` | 0 | Cores to use; 0 is all of them. The card's `settings.txt` says 4 |
| `think=0\|1` | 0 | Start with reasoning on |
| `temp=F` | 0.0 | Sampling temperature; 0.0 always picks the likeliest token |
| `topp=F` | 0.95 | Top-p threshold, when `temp` is not 0 |
| `seed=N` | 42 | The sampler's seed |
| `raw=0\|1` | 0 | Leave out Qwen3's chat template |
| `single_turn=0\|1` | 0 | Forget the conversation after every turn |
| `print_tokens=0\|1` | 0 | Print `PROMPT_TOKENS:` and `GEN_TOKENS:` lines with the token numbers |
| `shutdown=0\|1` | 0 | Power off after the `prompt=` turn |
| `llm_port=frames\|text\|off` | `frames` | The port for programs: the framed protocol; a second plain console; or untouched |
| `llm_baud=N` | 115200 | That port's baud rate. On the board it is 1,500,000 divided by a whole number, so 9600, 38400, 57600, 115200, 500000 and 1500000 come out within 0.2%, and 230400, 460800 and 921600 do not come out: they would be 7%, 9% and 19% off |

For example: `bootargs=threads=4 max_tokens=256 temp=0.7 seed=7`.

On the board, the card's own `settings.txt` and one edited by hand (`bootargs=threads=4 max_tokens=5`) have been booted, and `llm_port=text llm_baud=500000` from U-Boot's prompt; the framed protocol has run at 115200 and at 500000 baud; `raw=1` and `single_turn=1` have had a smoke run.

## The port for programs

The second serial port (UART4, header pins 16 and 18, 115200 baud) does not speak text. It carries frames with a checksum, so that a program can send a request, read the reply token by token, cancel it, and know from the counts and times at the end what happened.

### The client

`tools/llmserial.py` is a command and a library. It needs pyserial for a real port.

```bash
python3 tools/llmserial.py /dev/ttyUSB0 ping
python3 tools/llmserial.py /dev/ttyUSB0 ask "What is a cache?"
python3 tools/llmserial.py /dev/ttyUSB0 chat       # /clear starts over; Ctrl-C stops a reply
python3 tools/llmserial.py /dev/ttyUSB0 bench
```

Options: `--max-tokens`, `--temp`, `--top-p`, `--seed`, `--think`, `--baud`. On the board:

```text
$ python3 tools/llmserial.py /dev/ttyUSB0 ping
READY: protocol 1, 4 threads, context 2048
$ python3 tools/llmserial.py /dev/ttyUSB0 --max-tokens 64 bench
A CPU cache is a small amount of memory used to store frequently used data and instructions to reduce the number of times the CPU has to fetch them from main memory. It helps improve performance by minimizing the time the CPU spends retrieving data.
[end of turn] prefill 25 tok 96.80 tok/s, decode 47 tok 13.05 tok/s, ctx 74
```

As a library, with `tools/` on Python's path:

```python
from llmserial import LLM

with LLM("/dev/ttyUSB0") as llm:
    r = llm.generate("Hello", max_tokens=64, reset=True,
                     on_token=lambda b: print(b.decode(errors="replace"), end="", flush=True))
    print(r.reason, r.prompt_tokens, r.gen_tokens, r.position)    # r.text is the reply's bytes
```

`on_token` may call `llm.cancel()`. A refused request raises `ProtocolError` with the board's error code.

### The protocol

In short; `docs/DESIGN.md`, section 9, fixes every byte, and the client is 300 lines of Python.

A frame is a type byte, a body of 0 to 2,043 bytes and a CRC-32 (zlib's) of the two, least significant byte first, all COBS-encoded and ended by a zero byte:

```text
wire = COBS( type | body | crc32 ) 0x00
```

| Type | Name | Direction | Body |
| --- | --- | --- | --- |
| `0x01` | GENERATE | To the board | 16 bytes of flags and sampler settings, then the user's text, 1 to 2,027 bytes of UTF-8. The board adds the chat template |
| `0x02` | CANCEL | To the board | Empty |
| `0x03` | PING | To the board | Empty |
| `0x81` | READY | From the board | Protocol version, threads, context length. Sent at power-on and in answer to PING |
| `0x82` | TOKEN | From the board | One token's bytes. A token may end inside a UTF-8 character |
| `0x83` | DONE | From the board | 24 bytes: why it stopped, prompt and reply token counts, context position, prompt and reply times in nanoseconds |
| `0x84` | ERROR | From the board | One byte: 1 BAD_FRAME, 2 BAD_TYPE, 3 BAD_BODY, 4 BUSY, 5 CONTEXT_FULL |

```text
power-on            board: READY
PING                board: READY
GENERATE            board: TOKEN* DONE              or  board: ERROR
GENERATE, CANCEL    board: TOKEN* DONE(cancelled)
```

- Every GENERATE is answered by exactly one DONE or one ERROR.
- While a reply is being written the board acts on CANCEL only. Any other frame is answered BUSY, in the middle of the TOKEN stream, and the reply runs on to its DONE.
- The port does not start a new conversation by itself when the context fills, as the console does: it answers CONTEXT_FULL, and the program sends the request again with the reset flag.
- There is one model and one conversation. When a request comes from the other port than the one before, the conversation is reset first, and the console prints a line saying so.
- A damaged frame is answered BAD_FRAME and dropped; the next zero byte starts a clean one.
- Received bytes come by an interrupt into a ring of 4,096 bytes (design decision D13), so a frame of any length sent while the model computes arrives whole. There is no flow control: the board's header has no RTS or CTS pin.

No existing program speaks this protocol; a bridge to an HTTP interface would be a project of its own.

## How it works

The engine is upstream's, routine by routine, rewritten in A64 to this project's conventions; the platform under it is written fresh for this board, one file per concern as upstream has it. About 7,100 lines of assembly in all.

- **Boot (`boot.s`, `link.ld`).** U-Boot's `booti` enters at EL2 with the device tree's address. The image drops to EL1, clears its data, checks that the cores have the instructions the engine uses, maps memory one to one in 1 GiB blocks (the fourth GiB as devices), turns the caches on and installs exception vectors that print the fault and stop.
- **Device tree (`fdt.s`).** RAM, reservations, the cores, the firmware's call method, the settings and where the model is all come from the device tree U-Boot hands over, not from constants.
- **Memory (`runtime.s`).** The model is used where U-Boot loaded it, without a copy. Working memory is carved from the largest free range of RAM by a pointer that only moves up.
- **Cores (`smp.s`).** The other three cores are started through the firmware (PSCI) and wait for jobs: a job is published, every core takes its share, and the boot core waits for the last. Idle cores sleep.
- **Drivers (`drivers.s`).** Two UARTs (a 16550 on the board, a PL011 in QEMU, chosen at assembly), the timer, reset and power-off. On the board also: the cores from U-Boot's 816 MHz to 1416 MHz, the clocks of their path to memory, UART4's pins and clock, and the interrupt controller for the one interrupt the image takes, the port's received byte. Everything else is polled.
- **NPU (`npu.s`, board only).** The RK3566's NPU takes a share of the rows of every matrix product in the layers while the cores do the rest. It keeps its own copy of those weights in 528 MiB at `0x3f00_0000`, and is left off when that memory is not free. What a task's registers must hold was traced from Rockchip's library on the board (`npu-list.inc`); how to drive it is ours.
- **Engine (`engine/`).** `math.s`, `tokenizer.s` and `transformer.s` are upstream's routines. `matmul.s` is one `sdot` kernel, laid out for how the Cortex-A55 issues instructions. `rowq.s` (ours, D11) is the layers' arithmetic in the shipped image: weights rounded again to one scale a row, which the NPU can also compute. `head2.s` (ours, D10) finds the likeliest token in two passes over the 151,936-row output layer, a coarse one over all rows and an exact one over the few that could win. A prompt goes through the layers up to 32 tokens at a time, each matrix read once.
- **Chat (`kernel.s`) and the port (`serial.s`).** One generation loop serves both: it is given the text, the sampler's settings, where to write tokens and what to poll for a stop.

On the 8 GB board the model sits at `0x0a20_0000`, the NPU's copy at `0x3f00_0000`, and the working memory in the RAM above 4 GiB.

## Speed

On the board, 8 Dec 2026: the same prompt (25 tokens, "Explain how a CPU cache works in 3 concise sentences."), the same model file, four threads. Details and conditions are in the log below, "Against Linux on the same board".

| | Cores | Memory | Prompt, tok/s | Decode, tok/s |
| --- | --- | --- | --- | --- |
| This image as built and as on the card | 1416 MHz, 1.025 V | 1332 MHz | 96.7 | 13.2 |
| This image on Rockchip's settings for every RK3566 (commit `3718c13`) | 1416 MHz, 1.025 V | 1056 MHz | 79.7 | 10.3 |
| llama.cpp under Radxa's Linux, as Linux runs it | 1800 MHz, 1.050 V | 1332 MHz | 37.2 | 6.4 |
| llama.cpp, cores held to 1416 MHz | 1416 MHz, 0.925 V | 1332 MHz | 29.9 | 6.05 |
| The reference engine under Radxa's Linux, as Linux runs it | 1800 MHz, 1.050 V | 1332 MHz | 8.9 | 6.6 |
| The reference engine, cores held to 1416 MHz | 1416 MHz, 0.925 V | 1332 MHz | 8.3 | 6.1 |

The Linux rows were measured from a card whose memory set-up had been changed to 1332 MHz; Linux on Radxa's stock 1056 MHz was not measured. Like for like, with memory at 1332 MHz, the image takes the prompt 2.6 times as fast as llama.cpp and generates twice as fast: the first token comes after 0.26 s where llama.cpp takes 0.67 s, once llama.cpp has spent its 8 s starting. Without that memory clock and with Rockchip's own bus divider, the settings any RK3566 is specified for (log, "The card boots by a script, on settings every board can take"), it is still 2.1 and 1.6 times as fast as llama.cpp was with the faster memory.

How it got there, from 4.96 and 3.72 tok/s at first light, is the log of 7 and 8 Dec.

## Size

Bytes of code and constants per file in the `BOARD=radxa3w` image, on 9 Dec 2026 (`make BOARD=radxa3w size`). The rule is that the image is as small as it can be while giving the best performance without losing quality, with no fixed limit, and that a change which adds bytes says what they buy. For scale, upstream's x86 image is 27,164 bytes.

| File | Bytes |
| --- | --- |
| `boot.s` | 900 |
| `fdt.s` | 1,065 |
| `drivers.s` | 1,048 |
| `runtime.s` | 692 |
| `smp.s` | 1,444 |
| `kernel.s` | 3,199 |
| `serial.s` | 828 |
| `engine/math.s` | 2,168 |
| `engine/matmul.s` | 1,868 |
| `engine/head2.s` | 2,936 |
| `engine/rowq.s` | 2,800 |
| `npu.s` | 2,328 |
| `engine/tokenizer.s` | 436 |
| `engine/transformer.s` | 2,408 |
| **Image** | **24,140** |

The image's zeroed data is 2,166,144 bytes more, none of it in the file. The `BOARD=virt` image has no NPU code and is 21,484 bytes; the board's check image (`NPU_CHECK=1`) is 24,460.

What the larger additions bought and cost: the two-stage output layer (D10), 3,504 bytes, for decode at 12.56 tok/s where it was 11.33; the row-scaled layers and the NPU (D11), 5,856 bytes of which `npu.s`'s register list is 968, for a prompt at 96.7 tok/s where it was 21.7 and decode at 13.2; the port's interrupt (D13), 248 bytes, so that no received byte is lost while the model computes.

## Verified

Comparisons are byte for byte. The reference is the oracle: jpr5/llm.asm@251f38d, exact build, on the model named above. That is what the verification build is held to. The shipped image computes the layers in its own arithmetic (D11), and where a row says "the recordings" it is compared with `tests/expected/rowq/`, replies of that arithmetic recorded from the host build, which must agree at 1 and 4 threads before they are kept.

On the development machine and in QEMU (`make test`, `test-a55`, `test-qemu`, `test-qemu-a55`, `test-serial`, `test-serial-a55`):

| What | How | Result |
| --- | --- | --- |
| 19 engine routines | Kernel vectors, natively and under `qemu-aarch64 -cpu cortex-a55` | Match the oracle |
| Verification engine as a Linux program, five parity prompts | Verification kernel at 1 and 4 threads; `sdot` kernel at 1, 2, 3, 4, 8 threads; both under an emulated Cortex-A55 at 4 | Match the oracle |
| Shipped engine as a Linux program, five parity prompts | 1, 2, 3, 4, 8 threads; under an emulated Cortex-A55 at 4 | Match the recordings |
| The row-scaled kernel (`engine/rowq.s`) | `tests/rowq.py`: 316 cases against a statement of its arithmetic in numpy, natively; 266 on an emulated Cortex-A55 | Match |
| The output layer in two stages (`engine/head2.s`) | `tests/head2.py`: 126 random cases against the kernel's own logits, with the shipped and the verification kernel, natively and on an emulated Cortex-A55 | The kernel's largest logit, in the same place |
| Image in QEMU under KVM, five prompts from bootargs | 1 and 4 cores; one prompt at 7 cores | Match the recordings |
| Image in QEMU under KVM, console session | Two reference prompts with `/clear` and `/think` between, a follow-up turn, `/halt` | Match the recordings; conversation continues |
| Image with the verification kernel, under KVM | Five prompts and the session, 4 cores | Match the oracle |
| Image under an emulated Cortex-A55, entered at EL1 and at EL2 | Five prompts at 4 cores at each level; one prompt at 1 core at each level; the console session at EL2 | Match the recordings |
| Sampling (`temp=0.7 topp=0.9 seed=7`) | Image under KVM against the oracle, 40 tokens, before D11 | Same tokens |
| Failure paths | No model; 1 GiB of RAM | Stops with a message |
| The port for programs, five parity prompts through `tools/llmserial.py` | `virt-llm` image under KVM, 4 cores | TOKEN bytes and DONE counts match the recordings |
| Its protocol | READY and PING; follow-up turn, reset flag, default `max_tokens`, seeded sampling; CANCEL in decode and in prefill; 5 kinds of bad frame, 6 bad types, 6 bad bodies, BUSY three ways, CONTEXT_FULL, stop reason 3; the port taking the model from the console | Pass |
| The same on an emulated Cortex-A55 entered at EL2 | Shorter fuzz (40 + 40 rounds) and soak (20 requests) | Pass |
| Resynchronisation | Zeros, garbage, a cut frame, each of the 280 single-bit flips of a GENERATE frame | Only BAD_FRAME comes back; the next frame is served |
| Fuzz | 400 rounds of random bytes; 400 random well-formed frames checked against a model of the protocol, including wild sampler settings | Pass |
| Soak | 1,000 requests on the real model | No framing error in either direction; replies repeat exactly |
| `llm_port=text`, `llm_port=off` | `virt-llm` image | The console on the port matches the recordings; off sends nothing |

On the board, one Radxa ZERO 3W with 8 GB, at room temperature in open air. Each row's serial log is named in the log entry of its date.

| What | How | Result |
| --- | --- | --- |
| Verification build, five parity prompts | Typed at the console, 7 Dec 2026 | Every token of every reference (64, 53, 64, 96, 192) |
| Shipped image, the bench prompt | Every `/bench` since 8 Dec 2026, among them runs of 250 and 158 back to back from the card | The recorded reply every time; 96.4 to 96.9 and 13.2 tok/s |
| Shipped image, five parity prompts | Through the port for programs, 8 and 9 Dec 2026 | Match the recordings |
| The NPU against the cores (`NPU_CHECK=1`) | 8 Dec: 28,000 tasks, 103,605,696 results. 9 Dec, at the card's settings: 28,000 tasks, about 100 million results | None different; the NPU never failed to answer |
| The NPU's memory check | The model loaded across the NPU's memory, 9 Dec | The NPU stays off; the recorded reply, from the cores alone, at 51.8 and 12.25 tok/s |
| The card, power-on with no one typing | 8 and 9 Dec; on 9 Dec the card as `make card` wrote it at `d1895a6` (the same `image.img` as now; the card built since also carries `LICENSE.txt`), read back equal before it went in | `asm-llm>` 62 s after U-Boot starts, 4 of 4 cores; the recorded reply at 96.5 to 96.8 and 13.2 tok/s |
| The memory at 1332 MHz | 3 h 26 min without a pause, 8 Dec, an earlier image (tag `ddr1332`) with the cores at 1.000 V | 1,600 bench replies, 8 replies of 1,785 tokens and 40 parity runs, all right; no drift in speed |
| The port's protocol, with fuzz and the 1,000-request soak | 9 Dec, over one adapter: the image before the interrupt, from the card (without the `turns` group, which needs `max_tokens=5` at boot); the image with it, from RAM and from the card, every group | Pass; each soak 608 s, no framing error. The image before the interrupt fails the one case added with it, the largest request sent during a generation: it is not answered |

## Not verified

- Any board but the one: another ZERO 3W at the card's fast settings, a 4 GB board, a board with a boot loader on its eMMC.
- Heat. Nothing reads the temperature; every run was at room temperature in open air, and the longest without a pause was 3 h 26 min, on an earlier image. The plan's 24-hour soak will not be run; Tim Ellis decided on 9 Dec 2026 for a one-hour soak, later, and it has not been run yet.
- The cause of one loss of power during a soak on 8 Dec 2026 (log, "The LLM port on the board"). It has not happened again.
- The console and the port for programs in use at the same moment: QEMU 8.2.2 has one UART, and the board has been tested with one adapter, on one port at a time.
- The port for programs at baud rates other than 115200 and 500000 on the board.
- Serial bytes lost on a real wire: none were in 3,000 requests at 115200 baud and 1,000 at 500000; nothing provokes a loss.
- The NPU's give-up path: it has never failed to answer.
- `raw=1` and `single_turn=1` beyond a smoke run.
- More than 7 cores, and a core that fails to start.
- The exception handler's output in a test (it printed correctly once, for a bug during M4).
- The board's sections of `docs/DESIGN.md` were read against the source by Claude on 9 Dec 2026; no person has reviewed them.

## Milestones

The repository is a fork of `llm.asm-pi` at `b9144ed`, reworked on 6 Dec 2026 for the Radxa ZERO 3W only. Milestones 0 to 4 were done before the fork; every suite was re-run after the rework with a Cortex-A55 as the emulated CPU. First light on the board was on 7 Dec 2026.

| | Milestone | State |
| --- | --- | --- |
| M0 | Workstation, repository, oracle | Done |
| M1 | Design document | Reviewed 30 Nov 2026; board sections reworked 6 Dec 2026 and read against the source on 9 Dec 2026 |
| M2 | Engine port | Done |
| M3 | Bare metal on QEMU `virt` | Done |
| M4 | LLM serial port in QEMU | Done |
| | Rework for the Radxa ZERO 3W | Done; its design sections read against the source and the board on 9 Dec 2026 (log, "Design review") |
| M5 | First light on the board | Console part done 7 Dec 2026; UART4, the LLM port, on 8 Dec 2026 |
| M6 | Model on the board | Five parity prompts match in the verification build and in the shipped image (7 Dec 2026); the protocol over a real wire run on 8 Dec 2026 |
| M7 | HDMI console | Dropped from the milestones (R3 in the plan); a stretch goal |
| M8 | Performance and hardening | Speed: done as D10 to D12. Serial receive: by interrupt since 9 Dec 2026 (D13); the protocol suite passes over the board's wire with it. Soak: one hour in place of the plan's 24, by Tim Ellis's decision of 9 Dec 2026; not yet run |
| M9 | Documentation and release | This guide, the root `README.md` and `LICENSE`: 9 Dec 2026. No card image is published; users build the card with `make model`, `make parts` and `make card`, by [CARD.md](CARD.md). The issue upstream asking to be listed is on hold: Tim Ellis is not sure it can go upstream now that the rules have been changed |

## Log

**M0.** Oracle built, model exported, references and kernel vectors recorded, hello image booted in QEMU. Found: QEMU 8.2.2 `virt` has one PL011; PSCI is `hvc` when entered at EL1 and `smc` at EL2.

**M1.** `docs/DESIGN.md` reviewed. D1 to D8 accepted; D9 added: cores are discovered from the device tree and started as upstream does.

**M2.** Engine ported: `math.s`, `matmul.s`, `tokenizer.s`, `transformer.s`, and the pool half of `smp.s`. The shipped `sdot` kernel gives the same bytes as the verification kernel on the real model.

**M3.** Platform written: `boot.s`, `fdt.s`, `drivers.s`, `runtime.s`, bring-up in `smp.s`, `kernel.s`. First boot under KVM came up with 4 of 4 cores and the oracle's tokens.

**M4.** `serial.s` and `tools/llmserial.py` written; the chat turn in `kernel.s` became `generate`, one loop for both ports. The protocol suite (`make test-serial`) passed on its first full run. Two things were settled beyond the design as reviewed: an ERROR can arrive in the middle of a TOKEN stream (for a frame the host should not have sent), and a request cancelled during prefill leaves the conversation untouched. The soak ran on the real model, not a synthetic one: 1,000 requests take under three minutes.

**Rework for the Radxa ZERO 3W (6 Dec 2026).** `board.inc` describes the RK3566: UART2 as console, UART4 as LLM port, peripherals in the fourth GiB. `drivers.s` assembles its register access for a 16550 on the board and a PL011 in QEMU. The Raspberry Pi target, the planned framebuffer console and the planned SD driver are gone. All suites pass again: kernel vectors, engine parity, QEMU boots and the protocol suite, under KVM and on an emulated Cortex-A55 at EL1 and EL2.

Bench preparation the same day: the SD card carries Radxa's image `rsdk-b1` (its U-Boot is Radxa's vendor build, so the load addresses in the plan, taken from mainline, are to be read from its log), with our image and the model in `/llm/` on the root partition.

**First light (7 Dec 2026).** Log: `tests/logs/2026-12-07-first-power-on.log`. Board: Radxa ZERO 3W, 8 GB, no eMMC, SD card with Radxa's image `rsdk-b1`.

Confirmed or corrected against the plan's facts table:

| Fact | On the board |
| --- | --- |
| U-Boot | Radxa's vendor build, `rk2410-2017.09-51-f7a5177`, with Rockchip's BL31 v1.45 and DDR blob v1.23. Not mainline |
| Load addresses | Kernel `0x0028_0000`, device tree `0x0830_0000`, initrd `0x0A20_0000`. The plan's were mainline's |
| RAM | `0x0020_0000` to `0xF000_0000`, and `0x1_0000_0000` to `0x2_0000_0000`. The arena took the upper 4 GiB |
| Memory node | Named `memory`, without an address. `fdt.s` only knew `memory@...` and reported no RAM; fixed |
| Console UART | The 16550 code works at U-Boot's 1,500,000 baud. Board to host is clean; host to board flips a bit now and then over jumper wires |
| Cores | 4 of 4 online through PSCI over SMC |
| Model as initrd (gate G1) | 614 MiB loaded intact (CRC-32 matches the host's) in 147 s, 4.2 MiB/s |
| CPU clock | U-Boot leaves the cores at 816 MHz |

First generation, `/bench` with `max_tokens=32`: the 25 prompt tokens and all 32 generated tokens equal the first 32 of the oracle's reference for that prompt. Prefill 4.96 tok/s, decode 3.72 tok/s, 4 cores at 816 MHz, shipped `sdot` kernel.

The image was typed into RAM with U-Boot's `mw` for this boot, because the card held the build from before the `fdt.s` fix. `tools/console.py` is the bench console that did it.

**Parity on the board (7 Dec 2026).** Log: `tests/logs/2026-12-07-parity-exact.log`. Verification build (`EXACT=1`), booted with `max_tokens=192 print_tokens=1`, the five reference prompts typed at the console with `/clear` between them and `/think` for the last.

| Prompt | Prompt tokens | Generated tokens | Text | Prefill, decode (tok/s) |
| --- | --- | --- | --- | --- |
| phase1-cache-64 | Match | First 64 of 192 match all 64 of the reference | Reference is its prefix | 4.55, 3.25 |
| en-concise-64 | Match | All 53 match; ends at the same token | Identical | 4.55, 3.31 |
| ru-utf8-64 | Match | First 64 of 72 match all 64 | Reference is its prefix | 4.55, 3.30 |
| logic-math-96 | Match | All 96 match | Identical | 4.55, 3.29 |
| think-mode-192 | Match | All 192 match | Identical | 4.53, 3.28 |

The references were recorded with a token limit per prompt (64, 64, 64, 96, 192); the board ran with one limit of 192, so two replies run on past their reference, and those are compared up to the reference's length. Greedy decoding makes that a strict test.

Also learned: `/reboot` returns the board to U-Boot through PSCI, and the model in RAM survives that reset (its CRC-32 still matches), so a new image needs no reload from the card. This U-Boot has no `loady`, `loadb` or `loadx`; an image goes in with `mw`, about 2.5 minutes. An empty line at U-Boot's prompt repeats the last command.

**CPU clock and the shipped kernel (7 Dec 2026).** Logs: `tests/logs/2026-12-07-uboot-probe.log`, `tests/logs/2026-12-07-clock-1416.log`.

`board_init` in `drivers.s` now raises the cores from U-Boot's 816 MHz to 1416 MHz before anything else runs: the bus dividers for the new rate, the cores on the 24 MHz crystal while the PLL is reprogrammed, and back once it has locked. The clock unit at `0xFDD2_0000` takes these writes from non-secure EL2; no firmware call is involved. It was tried by hand from U-Boot's prompt first, then from the image after a reset back to 816 MHz, with the same result.

| `/bench`, shipped `sdot` kernel, 4 cores | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- |
| 816 MHz | 4.96 | 3.72 |
| 1416 MHz | 7.55 | 5.53 |

At 1416 MHz the shipped image gave the reference tokens for all five parity prompts (64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192; decode 5.42 to 5.53 tok/s), run as in the verification build's table above.

Why 1416 MHz and no more: vdd_cpu is 1.000 V as U-Boot leaves it (`regulator status`), and mainline Linux and Radxa's kernel both treat this board's chip as an RK3566T, whose top operating point is 1416 MHz at 1.000 to 1.025 V. Whether this unit is a T part has not been read from its OTP. Higher rates need the regulator on I2C0 raised first (1608 MHz at 1.100 V, 1800 MHz at 1.150 V on a full RK3566) and no code for that exists.

Not done, and a risk to know about: nothing reads the temperature, so the clock never drops. The temperature sensor at `0xFE71_0000` accepted Linux's set-up sequence from U-Boot's prompt (clock gates open, its clocks at the kernel's rates, a reset pulse, automatic mode on) and still returned 0 for both channels. Public measurements of this board under Linux at this operating point show about 71 °C after ten minutes of four-core load without a heatsink being stated. Runs so far here have been a few minutes long.

`uart_init` became `board_init`. `tools/console.py` now asks U-Boot for a fresh prompt with Ctrl-C when it starts at one.

**NPU probe (7 Dec 2026).** Log: `tests/logs/2026-12-07-npu-probe.log`. A look only, from U-Boot's prompt, to see whether the register map of mainline Linux's Rocket driver (`drivers/accel/rocket`, which names only the RK3588) fits the RK3566's NPU at `0xFDE4_0000`. No code in the image touches the NPU.

| Step | Result |
| --- | --- |
| State after U-Boot | Domain off (PMU `0xFDD9_0098` bit 1 set), clock gates open, resets released, supply vdd_gpu at 0.900 V |
| Power on: `0xFDD9_00A0` = `0x0002_0000` | Status bit 1 clears |
| Bus active: `0xFDD9_0050` = `0x0004_0000` | Acknowledge and idle bits 2 clear |
| Sequencer block, offset 0 | Readable. Version registers at 0 and 4 read 0; `0x10` = 1, `0x18` = `0xF`, `0x20` = `0x8001_FFFF`, `0x3C` = `0x5000` |
| Blocks at `0x1000`, `0x3000`, `0x4000` | Readable, where Rocket puts its convolution, core and output blocks; `0x300C` = `0x1000`, `0x400C` = `0x18` |
| Block at `0xF000` | The read never returned and U-Boot hung; the board needed a power cycle. Rocket has a global enable there for the RK3588; this chip has nothing at that address |

So the NPU can be powered and reached from our exception level with two writes, and its blocks sit where Rocket's header says, with at least one difference. What neither kernel driver contains is how to program an operation: they pass on command lists built by Mesa's userspace driver or Rockchip's closed library.

**Radxa's Linux on the board, and Rockchip's matmul on the NPU (7 Dec 2026).** Log: `tests/logs/2026-12-07-linux-npu.log`. The card's Debian was booted once with Radxa's "Enable NPU" overlay switched on and a run-once service that printed what follows. The benchmark and tracer are two small C programs kept outside this repository (`llm.asm-refs/npu-bench/`); they call Rockchip's closed `librknnrt` 2.3.0 through its matmul interface, int8 by int8 to int32.

What Linux knows about this unit:

| Item | Value |
| --- | --- |
| Chip | OTP reads `RK` `35 66`; byte `0x22` is `0x51`, and a non-zero low half there is how Radxa's kernel recognises an RK3566T |
| Silicon bin | The vendor kernel's best of four (`pvtm-volt-sel=3`): 1416 MHz at 0.925 V, 1608 MHz at 1.000 V, 1800 MHz at 1.050 V |
| What this kernel does | Runs the cores at 1800 MHz and 1.050 V, from the ring oscillator (clock select bit 15 set), not from the PLL directly. It does not apply the T part's 1416 MHz limit |
| Memory clock | 780 MHz when sampled; Linux scales it. Our image runs at the 1056 MHz U-Boot leaves |
| Temperature | 34 °C idle. Sensor registers as Linux leaves them: `USER_CON` `0xFC0`, `AUTO_CON` `0x10033`, `INT_EN` `0x303`, clock select `0x1725`, GRF `0x107` |

The sensor still reads 0 from U-Boot's prompt with those same values, all three of its resets pulsed and its thresholds set. Whatever else Linux does to start it has not been found.

Rockchip's library on the NPU, one matmul per run, weights streamed per second:

| A (M x K) times B (K x N) | Time per run | Weights per second |
| --- | --- | --- |
| 1 x 1024, 1024 x 1024 | 0.27 ms | 3.8 GB |
| 1 x 1024, 1024 x 3072 | 0.80 ms | 3.9 GB |
| 1 x 3072, 3072 x 1024 | 0.77 ms | 4.1 GB |
| 1 x 1024, 1024 x 151936 (the output layer) | 32.0 ms | 4.9 GB |
| 4 x 1024, 1024 x 3072 | 1.08 ms | 2.9 GB, for four rows of A at once |

Every result was spot-checked against the same sum on the CPU. For comparison, our image's four cores at 1416 MHz get through the model's 614 MiB 5.53 times a second, 3.4 GB/s, with everything else a token needs included.

The traces: each matmul is one task of 113 register writes, a 1 x 1 convolution. They decode with the register names in Linux's Rocket driver, and between shapes only about fifteen values change, in step with M, K, N and the three buffer addresses.

`tools/console.py` now starts stopping autoboot when U-Boot's banner shows, not at the first byte, so it can ride through a Linux shutdown.

**1608 MHz, and batched prefill (7 Dec 2026).** Logs: `tests/logs/2026-12-07-clock-1608.log`, `tests/logs/2026-12-07-prefill-probe.log`, `tests/logs/2026-12-07-batched-prefill.log`.

*Clock.* `board_init` now sets 1608 MHz, still at U-Boot's 1.000 V, the voltage Rockchip's kernel uses for that rate on this unit's silicon grade. It is above the 1416 MHz the RK3566T is sold for, and nothing reads the temperature. Tried first by patching the PLL word of the 1416 MHz image in RAM: all five parity prompts gave the reference tokens, then the 192-token think prompt was run 16 more times, 519 s of generation, every reply identical to the reference and decode steady at 5.88 to 5.90 tok/s.

*Where a token's time goes.* An experimental image did every 16 KiB chunk of weight rows two and four times over. A pass over rows already in the L1 cache cost 53 ms per prompt token against 123 ms for the pass that brings them from memory (47 ms with 8 KiB chunks, 81 ms with 128 KiB). So most of a token is waiting for memory, and a second token can share the wait.

*Batched prefill.* `forward_n` takes up to 8 prompt tokens through the layers together, reading each matrix once (docs/DESIGN.md, the thread pool section). Each token's arithmetic is unchanged. All suites pass with it: kernel vectors, engine parity in both kernels at every thread count, the QEMU boots and the protocol suite. On the board, `/bench` (25 prompt tokens):

| Clock, batch | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- |
| 816 MHz, 1 | 4.96 | 3.72 |
| 1416 MHz, 1 | 7.55 | 5.53 |
| 1608 MHz, 1 | 8.09 | 5.94 |
| 1608 MHz, 2 | 10.90 | 5.93 |
| 1608 MHz, 4 | 12.51 | 5.95 |
| 1608 MHz, 6 | 13.11 | 5.92 |
| 1608 MHz, 8 (shipped) | 13.36 | 5.92 |

The prefill figure includes the one pass over the output layer that every prompt ends with. With the shipped image the five parity prompts again gave the reference tokens (64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192; prefill 13.30 to 13.74 tok/s), and a second turn in the same conversation ran normally.

The batch sizes other than 8 were the same image with one instruction patched in RAM. The image is kept in RAM across resets at `0x0100_0000` and copied back with U-Boot's `cp.b`, so only the first of a series is typed in.

One thing to know from the earlier probe log: the board was power-cycled with the card in, Radxa's Linux started its first boot, and the card was pulled 21 s in, while mounted. The file system recovered from its journal and everything read from the card since has checked out, but the card should come out only with the power off or at U-Boot's prompt.

**A row kernel for the Cortex-A55, and back to 1416 MHz (7 Dec 2026).** Logs: `tests/logs/2026-12-07-kernel-probe.log`, `tests/logs/2026-12-07-a55-primitives.log`, `tests/logs/2026-12-07-kernel-v2.log`.

*How this core issues instructions.* Small loops were timed from U-Boot with `go`, cores at 816 MHz against the 24 MHz counter. The A55 issues two instructions a cycle, in order, and only one of a pair may be a 128-bit vector instruction. Beside one it takes an 8-byte load (`ldr d`), an integer instruction, a `prfm` or `fmov d, xzr`, but not `movi`, `ins` or a 64-bit vector instruction. `ldr q` takes two cycles with nothing beside it and `ldp q` four. A load into the upper half of a register (`ld1 {v.d}[1]`) takes one cycle, with only an integer instruction beside it. `sdot`, `scvtf` and `fmla` take four cycles each and nothing runs ahead of an instruction that is waiting for its input; `sdot` into its own accumulator takes one.

*The kernel.* `rows` in `engine/matmul.s` is rewritten around those rules: 16 bytes are loaded as two halves, the first beside a vector instruction, and a 128-byte group is done in stages of four instructions of a kind so that nothing waits on the one before it. The arithmetic and its order are unchanged, and every suite passes with the same bytes as before. With the weights in the cache, the old row kernel took 24.6 cycles per 32-byte block and this one 13.0 (K = 1024; 11.9 at K = 3072). Upstream's prefetch of the weights one row ahead is gone, because it slowed the board's own prefetcher; the one prefetch left is for the next row's scales, the only lines the core does not see coming.

*1608 MHz does not run it.* The image with this kernel at 1608 MHz trapped in the first prefill of `/bench`, twice: once as an undefined instruction at a valid `fmla` (`elr` `0x40254c`), and once, after a power cycle, at an address outside the image (`0xd246a4`). The trap handler was patched in RAM to reset instead of halting; after the reset the image in RAM still compared equal to its copy, all 3,481 words, and the model's CRC-32 was right. With only the PLL word changed to 1416 MHz the same image ran every time. So at 1608 MHz and 1.000 V, the vendor kernel's own operating point for this unit, the cores misexecute this kernel. The earlier image ran 1608 MHz with the old kernel for 519 s without a wrong token, so its margin was thin, not absent. `board_init` is back at 1416 MHz. Raising vdd_cpu has not been tried.

*Results.* `/bench`, 25 prompt tokens and 53 generated, the reply identical to the reference in all ten runs. SCLK and ACLK are the cluster's two bus clocks (`CRU_CLKSEL_CON2` and `CON5`), set from U-Boot before `booti`; the image does not touch them.

| Cores, SCLK / ACLK (MHz) | Kernel | Threads | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- | --- | --- |
| 1608, 804 / 402 | old | 4 | 13.36 | 5.92 |
| 1608, 804 / 402 | new | 4 | traps | traps |
| 1416, 708 / 354 (shipped) | new | 4 | 17.48 | 6.26 |
| 1416, 708 / 708 | new | 4 | 17.68 | 6.54 |
| 1416, 708 / 708 | new | 2 | 10.31 | 5.75 |
| 816, 816 / 408 | new | 4 | 12.30 | 6.28 |
| 816, 816 / 816 | new | 4 | 12.36 | 6.47 |

The shipped row is the image as built, bar the patched trap handler. The five parity prompts have not been rerun on the board with this kernel.

*Decode waits for memory.* A decoded token reads 633 MB of weights, and halving the cores' clock does not slow it. In the `go` lab, each core reading 64 MiB of its own, the total read rate was the same for one core as for four, and followed the bus clocks: 2.85 GB/s at SCLK 408 / ACLK 204 (as U-Boot leaves them), 4.8 to 5.0 GB/s at 816 / 408, 5.0 to 5.2 GB/s at 816 / 816. Prefetching the stream in software gained at most 4% and at longer distances lost more than half. The image reaches 4.0 to 4.1 GB/s; why it falls short of the lab is not yet known. ACLK at 708 MHz is worth 4.5% of decode, but Rockchip's clock table keeps ACLK at a quarter of the cores' clock (450 MHz at most), so it is not shipped.

*Things to know at U-Boot's prompt.*

- `go` does not flush the instruction cache: a second binary typed over the first at the same address runs the first one's code. Use a new address.
- Cores started with PSCI from a `go` binary read memory with their caches off: the binary must be cleaned from the data cache (`dc cvac`) first. Cores left on make the next `CPU_ON` fail with -4; U-Boot's `reset` clears that.
- Reading the DDR controller (`md.l 0xfe250250`) is an external abort, and U-Boot's reset after it fails ("Please RESET the board"): only a power cycle recovers.
- After a reset the image at `0x0040_0000`, its copy at `0x0100_0000` and the model at `0x0a20_0000` are intact; the image's own data (around `0x0050_5000`) is cleared.

*Open when this was written, closed in the next section.* `threads=3` started two cores; `tools/console.py` sent a line for U-Boot whole, untested on the board.

**The cluster's clock, and asking for every line (7 Dec 2026, evening).** Log: `tests/logs/2026-12-07-decode-profile.log`. `/bench` throughout (25 prompt tokens, 53 generated); every run named here gave the reference tokens.

*Where a decoded token went.* A build with a counter around each job (kept outside the repository) showed every matrix shape and the output layer reading at the same 4.3 to 4.4 GB/s, the boot core busy for 96% of each job. No stage was the slow one; the rate itself was.

*The cluster's clock.* The four cores share a block (ARM's DSU: the L3 cache and the way out to memory) with a clock of its own, SCLK, and a bus clock ACLK divided from that. Rockchip's rate table sets SCLK to half the cores' PLL at every rate, never above 900 MHz, and ACLK to half of SCLK. Both dividers are plain fields in the clock unit (`CLKSEL_CON2` bits 3:0, `CON5` bits 12:8), and decode follows SCLK, not the cores:

| Cores (MHz), vdd_cpu | SCLK / ACLK (MHz) | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- | --- |
| 1416, 1.000 V | 708 / 354, Rockchip's | 17.49 | 6.24 |
| 1608, 1.050 V | 804 / 402, Rockchip's | 19.57 | 6.86 |
| 1800, 1.050 V | 900 / 450, Rockchip's | hung in the first prefill | |
| 1008, 1.000 V | 1008 / 504 | 14.97 | 7.25 |
| 1200, 1.000 V | 1200 / 600 | 17.46 | 7.87 |
| 1416, 1.000 V | 1416 / 708 | 20.13 | 8.30 |
| 1608, 1.050 V | 1608 / 804 | 22.30 | 8.55 |
| 1416, 1.000 V | 1416 / 1416 | hung before the banner | |

With SCLK undivided, 1200 MHz cores prefill as fast as 1416 MHz cores did with it halved, and decode a quarter faster. `board_init` now writes both dividers itself: SCLK from the cores' PLL undivided, ACLK half of it. That is outside Rockchip's table, on the evidence of this one board: 25 `/bench` runs in a row and the five parity prompts, below. ACLK undivided does not run. With three cores at 1416 / 1416 / 708 decode is 8.06 tok/s and with two 6.86, against 8.30 with four: the fourth core adds 3%, so memory is close to its limit.

*Voltage.* U-Boot's `regulator dev vdd_cpu; regulator value 1050000` raises the cores' supply from 1.000 V to the 1.050 V Radxa's kernel runs this unit at. With it 1608 MHz runs the kernel that trapped at 1.000 V; 1800 MHz hangs. Nothing in the image sets the regulator, so 1416 MHz at U-Boot's 1.000 V stays the shipped rate; 1608 MHz would be worth 11% of prefill and 3% of decode, and needs an I2C write to the RK860 on I2C0.

*Asking for every line.* The row kernel prefetched the next row's scales and nothing else, leaving the weights to the core's own prefetcher. Patching those three `prfm` out, and adding one per 64 bytes of weights at a distance patched in RAM, at 1416 / 1416 / 708:

| Software prefetch | Decode (tok/s) |
| --- | --- |
| None | 7.59 |
| The next row's first scale line | 8.02 |
| Its three scale lines (the kernel as it was) | 8.30 |
| Those, and the weights 1024 or 1152 bytes ahead | 8.66, 8.69 |
| Those, and the weights 512, 768, 896, 1280, 1536, 2048 or 4096 bytes ahead | 8.15, 7.48, 7.70, 7.44, 7.66, 7.36, 7.34 |
| Every line, 512 bytes ahead | 8.19 |
| Every line, 1024, 1536, 2048 or 3072 bytes ahead | 8.77, 8.81, 8.87, 8.88 |
| Every line, one row ahead | 8.88 |

The two good distances in the fourth row are the ones at which, for the commonest row length of 1088 bytes, the per-line prefetches and the three at the row's start together cover every line. At every other distance one line in seventeen is left for the core to fetch when it gets there, and that costs more than prefetching nothing along the weights. Once software asks for most lines the core's own prefetcher has no misses to learn from, so the lines left over are fetched cold. `rows` now asks for every line of the next row: its weights one line per 64 bytes done, its scales at the row's start. Prefill pays 3% (20.13 to 19.55 tok/s), because the two extra instructions per 128 bytes also run on the passes that find the weights in the cache.

The cores' prefetch controls (`CPUECTLR_EL1`) read `0x2808_BC00` from EL2, their reset values: five outstanding prefetches a core, the L3 prefetcher eight lines ahead. Writing the register from EL2 resets the board; the firmware keeps it.

*The image as built now.* 1416 / 1416 / 708 MHz at 1.000 V, every line prefetched:

| Run | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- |
| `/bench`, 25 times in one boot | 19.54 to 19.55 | 8.90 every time |
| Five parity prompts (64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192 tokens match) | 19.56 to 20.07 | 8.60 to 8.88 |

Before today's two changes the same bench gave 17.49 and 6.24. A decoded token now takes 110.7 ms: 100.7 ms in the matrix jobs (633 MB, so 6.3 GB/s), 3.9 ms in attention, 2.8 ms in SiLU, 1.2 ms quantising activations, 0.8 ms in the query and key norms, rotation and cache writes, 0.6 ms in the residual adds, and about 1 ms outside the forward pass. Those last figures are from a second counter build; much of the time outside the matrix jobs is one core reading lines the other three have just written.

Prefill batches of 16 and 32 (the same image, 14 words patched) gave 19.82 and 19.84 tok/s against 19.55 at 8: passes over the weights are no longer what prefill waits for.

*Closed.* `threads=3` starts three cores. The earlier two were the bench's doing: Rockchip's U-Boot appends `bootargs` to the ones already in the device tree in RAM, so an earlier run's `threads=2` was still there. The device tree is now loaded afresh before every `booti`. `tools/console.py` is back to typing a character at a time: sent whole, every line came back with bits flipped (`0x` as `0p`, `mw.l` as `mw,l`) and was caught by the echo and typed again, so nothing wrong was written and nothing was gained.

*More to know at U-Boot's prompt.* `mw.q` writes eight bytes a line and numbers need no `0x`, which halves the typing of an image. RAM survives a reset by the firmware (the trap handler's, or the one after a refused register write) but not a power cycle.

*Open.* SCLK at the cores' rate is tried on one board at room temperature and for minutes, not hours. 1608 MHz at 1.050 V is not adopted. The prefetches' two cycles per 128 bytes on cached passes might be placed where they cost nothing.

**Outside the matrix jobs (7 Dec 2026, late).** Same log. Three changes, each checked against the oracle on the host at 1, 2, 3, 4 and 8 threads before the board.

*SiLU and quantising on every core.* Both ran on the boot core and were slow for the same reason: their inputs had just been written by the other three cores, and the boot core had to fetch each line from them. The residual add shows the cost: 14 cycles a value for one `fadd`. SiLU is now a pool job over fours of values; `quant_x` takes a range of blocks and is published as a job once per input vector. The split matches the one the data was written with, so a core mostly reads its own lines.

*Attention reads the cache once.* Two query heads share each kv head. `attn_range` took the query heads one after the other, each walking the kv head's keys and then its values. At a few hundred positions that no longer fits a core's caches and every walk is a read from memory: over a 1000-token reply attention averaged 43 ms a token, against 3.9 ms in `/bench`. The pool now splits attention by kv head, and both query heads take each position's key, then each position's value, together. Each head's sums are in the same order as before. Asking for the cache ahead with `prfm`, as the row kernel does, made this slower at every distance tried (500-token reply: 8.42 tok/s without, 8.06 to 8.07 with) and is not in.

| Image | `/bench` prefill (tok/s) | `/bench` decode (tok/s) | 1000-token reply, decode (tok/s) |
| --- | --- | --- | --- |
| Clock and row prefetch (the section above) | 19.55 | 8.90 | 6.68 |
| SiLU on every core | 20.33 | 9.04 | |
| Quantising too | 20.67 | 9.11 | |
| Attention by kv head (as built now) | 20.69 | 9.22 | 7.59 |

The 6.68 is from the counter build, whose counters cost under 1%. The image as built now, on the board: `/bench` 25 times in one boot, prefill 20.68 to 20.71 tok/s, decode 9.22 or 9.23 every time, all 25 replies the reference tokens; the five parity prompts match (64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192), prefill 20.69 to 21.30, decode 9.06 to 9.23. This morning's image gave 13.36 and 5.92. Two replies of 1785 tokens one after the other, 272 s each to a context of 1826, were the same token for token and averaged 6.56 tok/s. At 1608 MHz and 1.050 V set from U-Boot, this image gives 22.98 and 9.35 in `/bench`.

*Idle cores sleep.* A worker with no job now waits in `wfe` and the boot core's `sev` wakes it, where it used to spin, also at the idle prompt. `/bench` is unchanged by it (prefill 20.69 to 20.70 tok/s, decode 9.22, three runs) and the five parity prompts match. The boot core still polls the console.

*Open.* A long reply is still a fifth slower than a short one: at position 1000 a token reads 229 MB of keys and values on top of 633 MB of weights, and attention's walk reaches about 4.6 GB/s where the row kernel reaches 6.3. `dot_f32` and `saxpy_f32` load 16 bytes at a time, which this core does slowly. The residual adds (0.6 ms a token) and the search for the largest logit are still on one core.

**The memory's banks (7 Dec 2026, night).** Same log. 1416 / 1416 / 708 MHz at 1.000 V throughout; every run named here gave the reference tokens. The measurements below are from builds made for them (`STREAM`, `LAB` and `TL` lines in the log) and from words patched in RAM; none of that code is in the tree.

*The prefetch, one instruction later.* The row kernel's `prfm` for the next row's weights is now inside `hi`, after the first of its eight loads, where it was before them. Prefill 20.69 to 20.97 tok/s, decode unchanged.

*What memory gives.* A test read 32 MB per stream, one 8-byte load per 64-byte line, one stream per core, and timed it:

| Streams | Software prefetch | GB/s in all |
| --- | --- | --- |
| 1 | none | 6.5 |
| 1 | 16 lines ahead | 3.4 |
| 2 | none | 6.5 to 6.7 |
| 2 | 16 lines ahead | 4.6 to 6.4, by where the streams are |
| 3 | 16 lines ahead | 6.4 to 7.2, by where the streams are |
| 4 | none | 5.3 to 6.1 |
| 4 | 16 lines ahead | 6.6, wherever they are |
| 4 | 4, 8, 32, 64, 128 lines ahead | 5.9, 6.2, 6.5, 6.3, 6.1 |
| 4 | 16 lines ahead, into L2 or L3 (`pldl2keep`, `pldl3keep`) | 4.5 |

One core alone, left to its own prefetcher, takes all that memory gives. The ceiling is memory's, about 6.5 GB/s with the DDR at 1056 MHz, and a decoded token reads 633 MB of weights: no arrangement of the cores gets far past 10 tok/s at this memory clock. The matrix jobs were at 6.3.

*Banks.* With two or three streams the rate depends on how far apart they are, with a period of 64 KiB: three streams 128 MiB apart plus 8 or 16 KiB each give 7.1 to 7.2 GB/s, plus 32 KiB 6.8, plus 64 KiB, or twice that and so on up to 8 MiB, 6.4 (two that do not fit: plus nothing 6.8, plus 16 MiB 7.1). That is the LPDDR4's eight banks, 8 KiB of addresses to a bank, the banks in turn: a bank has one row open, and two streams in different rows of one bank make it close and open a row at each turn.

*Where a token's time goes*, from counters in the pool, per decode pass: the head 25.5 ms (6.49 GB/s), down 14.5 ms (6.45), gate and up 29.8 ms (6.29), q, k and v 20.3 ms (6.16), o 10.6 ms (5.88); attention 3.1 ms, SiLU 0.9 ms, quantising 0.4 ms. A worker starts 0.2 us after the job is published, and in the matrix jobs the cores that finish first wait for the last for under 2% of the job: the pool itself costs nothing to speak of. The matrices differ by where the four cores' quarters start. With the balanced split those are 0 bytes apart modulo 64 KiB for q, k and v, 32 KiB for o and for gate and up, 48 KiB for down and 38 KiB for the head: the two fast ones are the two whose cores start in four different banks. Claiming an output line with `dc zva` before writing it changed nothing (9.20).

*Moving the quarters' starts* up to 63 rows, so that they are a chosen distance apart modulo 64 KiB:

| Distance between one core's start and the next's | Decode (tok/s) |
| --- | --- |
| 0 | 9.09 |
| 8, 16, 24 KiB | 9.22, 9.33, 9.25 |
| 40, 44, 46 KiB | 9.26, 9.03, 9.22 |
| 48 KiB | 9.38 |
| 50, 52, 56 KiB | 9.26, 9.18, 9.19 |

Two banks apart is best and a few KiB off loses it: the cores do not keep step, so streams that start apart drift into each other's banks. Prefill lost 3.5% to the uneven quarters. Not adopted.

*By bank.* What is in the tree: for a matmul of one vector on four cores, thread `t` takes the rows whose weights start in quarter `t` of every 64 KiB of memory, two banks, about 15 rows at a time at 1088 bytes a row. No drift can bring two cores into one bank; only a row's end reaches into the next core's. From a run's last row the kernel asks for the first row of the core's next run, 48 KiB on. Matmuls of more than one vector (prefill) and other thread counts keep the balanced split.

| Split of a decode step's rows | Decode (tok/s) |
| --- | --- |
| Balanced quarters (as it was) | 9.22 |
| By 16 KiB: two banks a core (as built now) | 9.46 to 9.47 |
| By 8 KiB: banks 0 and 4, 1 and 5, ... | 9.47 |
| By 32 KiB: cores 0 and 2 in the same banks | 9.15 |
| Three cores, banks 3 : 3 : 2 | 8.18, 8.32 |
| Four cores, banks 3 : 3 : 1 : 1 | 7.81 |
| Two cores, four banks each | 6.92 |
| Balanced, `threads=3` and `threads=2` | 9.03, 7.06 |

The image as built now, on the board: `/bench` 25 times in one boot, prefill 20.96 or 20.97 tok/s, decode 9.47 every time, all 25 replies the reference tokens; the five parity prompts match (64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192), prefill 20.96 to 21.51, decode 9.28 to 9.46. A 1000-token reply decodes at 7.78 tok/s (7.59 before) and is token for token the first 1000 of the 1785-token replies above.

*Open.* The banks' layout is measured on this one board, with 8 GB; another memory part may map addresses otherwise, and then this split is merely no better than the balanced one. Four cores' streams stop at 6.6 GB/s where three reach 7.2, for a reason not found; three cores cannot use it, a core alone keeping up with about 2.2 GB/s of weights. The attention walk does not gain the same way: with each kv head's part of the cache 8 KiB further on than the one before, so that the four cores' walks are two banks apart, `/bench` gave 9.49 and a 1000-token reply 7.80 against 7.78, and that is not in. What is left for decode is the memory clock: a DDR set-up faster than 1056 MHz, which is in the SD card's boot loader and has not been tried.

**The memory clock (7 Dec 2026, night).** Log: `tests/logs/2026-12-07-ddr-clock.log`. The one change in the tree is a clock divider in `board_init`; the rest is on the SD card, in the boot loader's DDR set-up, and is this card's state, not something the image does.

*What sets the DDR's clock.* Rockchip's DDR blob, the first thing the boot ROM runs from the card: here v1.23, built for 1056 MHz. The blob Rockchip gives the RK3568 for 1332 and 1560 MHz is the same code: in `rkbin`'s v1.26 the RK3566 1056 MHz and RK3568 1560 MHz files differ in 33 bytes, the frequencies and the build stamp. Rockchip's `ddrbin_tool.py` set `lp4_freq` and `lp4x_freq` to 1332 in the card's own blob: 4 bytes, and 10 of its date. The loader block holds a SHA-256 of the blob and one of its own header, which were recomputed. In all 78 bytes change in sectors 64 to 183 of the card.

*How it was written.* From U-Boot's prompt, nothing on the host: `mmc read` of the 120 sectors into RAM, `crc32` (`15387d33`, the same as those sectors of Radxa's image file on the host, so the original is kept), 78 `mw.b`, `crc32` again (`73f1e5f0`, the same as the block built on the host), `mmc write`, and a read back with the same sum. The way back is the same with the original bytes, and was taken once and checked: 1056 MHz again, and this image there gives the figures it gave before (20.95 and 9.46). Copies of the three 61,440-byte blocks (original, 1332, 1560) are beside Radxa's image, in `llm.asm-refs/radxa-image/ddr-test/`. If a blob ever fails to train, the card will not boot and the original block has to be written back with the card in a reader.

*1332 MHz was slower at first.* The blob trained (`change to: 1332MHz(final freq)`), the model in RAM still summed right, and `/bench` fell to 20.27 and 7.13. The stream test of the section before gave 4.88 GB/s whatever the number of streams, where it had given 6.6. The DDR's PLL was right (666 MHz, half the DDR clock; 528 at 1056). What had changed is the clock of the port the rest of the chip reads memory through, `clk_msch`: the blob leaves its divider (`CRU_CLKSEL_CON10`, bits 1:0) at 1 for 1056 MHz and sets it to 2 for 1332, so the port ran at 333 MHz where it had run at 528. That port moves 16 bytes a cycle at best:

| DDR clock | `clk_msch` | Four streams (GB/s) | `/bench` decode (tok/s) |
| --- | --- | --- | --- |
| 1056 MHz | 528 MHz (as the blob leaves it) | 6.6 | 9.47 |
| 1332 MHz | 222 MHz (divider 3, written from U-Boot) | 3.35 | 4.95 |
| 1332 MHz | 333 MHz (as the blob leaves it) | 4.88 | 7.13 |
| 1332 MHz | 666 MHz (divider 1) | 8.0 | 11.32 |

The decode figures in the middle two rows are from the stream-test build, whose split is the balanced one; with divider 1 that build gave 11.09. Three streams reach 8.65 GB/s with divider 1.

*In the tree.* `board_init` writes divider 1. At 1056 MHz that is what is already there. At 1332 MHz it clocks the port a quarter faster than the blob does at 1056 MHz, the fastest the blob was seen to run it.

*The image as built now, with the card's DDR at 1332 MHz.* 1416 MHz cores at 1.000 V as before.

| Run | Result |
| --- | --- |
| `/bench`, 50 times in one boot | Prefill 21.51 to 21.53 tok/s, decode 11.32 every time, all 50 replies the reference tokens |
| `/bench`, 200 times in one boot, 20 minutes | Prefill 21.50 to 21.53 tok/s, decode 11.31 every time, all 200 replies the reference tokens |
| Five parity prompts | 64 of 64, 53 of 53, 64 of 64, 96 of 96, 192 of 192 match; prefill 21.53 to 21.87, decode 11.05 to 11.32 |
| The 1785-token reply | Token for token the same as at 1056 MHz; 234 s, 7.62 tok/s (272 s, 6.56) |
| The model copied to three other places in RAM, one above 4 GiB, with the port at 666 MHz, from U-Boot | Each 643 MB copy sums to the model's CRC |

Against the image of the section before on the stock card: prefill 20.96 to 21.52, decode 9.47 to 11.32. After the second write of the 1332 MHz block the bench gave 11.31: the blob trains anew at each boot.

*Open.* All of this is one board, at room temperature, for under an hour. Radxa ships the board at 1056 MHz, and Rockchip gives the RK3566 no faster blob; the 666 MHz port clock is faster than the blob chose at either frequency tried. 1560 MHz is not tried: the port would have to run at 780 MHz to be worth it, and a blob that fails to train costs a trip to a card reader. A card without the changed block runs this image as before.

**Soak at 1332 MHz (8 Dec 2026, night).** Log: `tests/logs/2026-12-07-ddr-soak.log`. Tag `ddr1332`. Nothing in the tree changed; this is the image of the section before, run for 3 h 26 min without a pause, in eight cycles. A cycle is three boots and stops the soak at the first check that fails. None did.

| Each cycle | Over the eight |
| --- | --- |
| `/bench`, 200 times in one boot | 1,600 replies, all the reference tokens; prefill 21.49 to 21.54 tok/s, decode 11.31 or 11.32 |
| The 1785-token reply | Eight times the same 1785 tokens; 234.0 to 234.3 s, 7.61 or 7.62 tok/s |
| Five parity prompts | All match, eight times; prefill 21.51 to 21.87, decode 11.04 to 11.32 |
| The model copied above 4 GiB with the port at 666 MHz, from U-Boot | Eight copies of 643 MB, each summing to the model's CRC |
| The model's CRC as U-Boot loads it, each boot | Right at all 24 boots; the blob trained to 1332 MHz at each |

Decode did not drift: the first and the last cycle's benches are the same to 0.01 tok/s.

*Two earlier starts are in the same log.* The first was stopped by hand after its 200 benches (all the reference tokens, 11.32) to give the board to another test; its long reply finished at 7.62 tok/s and was not checked. The second stopped after one bench saying the board did not answer. The board was idle at its prompt: the test script had reused a run label and counted the first start's lines. The run above uses labels of its own (`zb1` and so on).

*Open.* Still one board at room temperature, in open air; the chip's temperature is not read, so how near the cores run to their limit is not known. 1560 MHz is not tried.

**The output layer in two stages (8 Dec 2026).** Log: `tests/logs/2026-12-08-head2.log`. Design: `docs/DESIGN.md` D10 and section 6, accepted by Tim Ellis on 8 Dec 2026 as the one exception to rule 3. 1416 MHz cores, 1332 MHz memory, as the section before.

A decode step ended with the output layer: 148 MiB of weights read for one index, 21.0 ms of each token's 88. For a greedy pick the image now reads a coarse copy of half the size first, which gives every logit an upper and a lower limit, and then has the kernel compute only the rows that could hold the largest. The token picked is the one the whole matmul would pick; the proof is in the header of `engine/head2.s` and the test is `tests/head2.py`. With a temperature the whole matmul runs as before.

| `/bench`, 4 cores | Before (tag `ddr1332`) | Now |
| --- | --- | --- |
| Decode, tok/s | 11.33 | 12.56 |
| Prefill, tok/s | 21.5 | 21.68 |
| The 1785-token reply, decode tok/s | 7.62 | 8.19 |
| Output layer, ms a token (counter build) | 21.0 | 12.1 |
| U-Boot's "Starting kernel" to the prompt, s | 0.01 | 1.30 |
| Arena taken by the engine beyond the model | | 82 MiB more |
| Image, bytes | 14,356 | 17,860 |

Prefill gains only its one output layer per prompt. The long reply gains less than `/bench` in proportion: the saving is the same 9 ms a token, and a token late in a long context takes longer in attention.

*Soak.* 46 minutes in three cycles, each of three boots, stopping at the first check that fails. None did.

| Each cycle | Over the three |
| --- | --- |
| `/bench`, 100 times in one boot | 300 replies, all the reference tokens; prefill 21.66 to 21.70 tok/s, decode 12.55 or 12.56 |
| The 1785-token reply | Three times the same 1785 tokens as before the change; 217.8 to 217.9 s, 8.19 tok/s |
| Five parity prompts, to 192 tokens | All match, three times; prefill 21.67 to 21.98, decode 12.20 to 12.56 |
| The model's CRC as U-Boot loads it, each boot | Right at all 9 boots |

The parity replies were compared over their whole length here, up to 192 tokens, against the host build's; the repository's references stop at each prompt's own limit and are the first tokens of the same replies.

*What was measured on the way* (counter builds of the lab tree, in the lab branch's log, below). The rows the kernel recomputes were 1,540 a step on `/bench`'s prompt, 2,450 on a long history and 5,680 on the Russian prompt, of 151,936. The first pass is close to what memory gives on four cores: its ticks at 2, 3 and 4 cores were 27.5M, 18.7M and 15.1M for the 52 steps. Asking for its weights 512, 1,024 or 2,048 bytes ahead made under 1% of difference and not asking cost the pass 8%; sharing its rows out by memory bank, as `matmul_banks` does, made none, so it is not done. The coarse copy was first built on one core in 5.3 s; it is built by the pool in 1.3 s.

*Not done.* A sampled token (`temp` above 0) still pays the whole output layer. The chip's temperature is still not read.

**Set aside, kept as a possible option: row-scaled weights for the prompt (8 Dec 2026).** Decided by Tim Ellis on 8 Dec 2026: not for main; keep it findable. Branch `lab/rowq` in this repository (local, five commits on `cc64b1a`, not pushed): `engine/rowq.s`, its tests and tools under `lab/rowq/` and `lab/head2/`, and its board log `tests/logs/2026-12-08-rowq.log` on that branch.

What it is: every layer matrix is kept a second time with one scale a row instead of one per 32 weights, its weights rounded again to that scale, and activations are quantised to 15 bits with one scale a vector. A row's result is then one integer, and a kernel made for the Cortex-A55's issue rules computes eight prompt tokens against sixteen bytes of weights per load. Row-scaled batches are 2.3 times as fast as the kernel's.

| On the board, final lab image | Prefill tok/s | Decode tok/s | Replies |
| --- | --- | --- | --- |
| main, with the two-stage output layer | 21.68 | 12.56 | The oracle's |
| Prompt batches row-scaled (`RQ_MIN_N=2`) | 49.93 | 12.55 | Not the oracle's; the same as a host build of this arithmetic |
| Every batch row-scaled (`RQ_MIN_N=1`) | 49.94 | 12.75 | The same |

Each of the three was soaked: 100 benches, a 2,000-token reply and the five prompts a cycle, every reply compared with the host build's tokens (`lab/head2/soak-*.out` on the branch).

Why it is not on main. The second rounding of the weights changes the model's output: replies differ from the oracle's after a few tokens, so rule 8's byte-for-byte check would have nothing to compare with, and it is a second matmul kernel (rule 3). How much it changes, measured against the same weights with float activations on 1,743 positions of the model's own replies (`lab/head2/qref.py`): the shipped arithmetic is 0.0013 nats of KL divergence from that reference and picks a different top token at 1.15% of positions; row-scaled prompt batches 0.0022 and 1.72%; every batch row-scaled 0.0030 and 2.01%; for scale, the same weights rounded to 7 bits 0.0053 and 3.04%. All of the difference is the weights' second rounding; 15-bit activations alone are closer to float than the shipped 8-bit ones. It also costs 1.5 s at boot and 420 MiB of the arena for the copies.

Two things from that work that hold beyond it:

- *Where a buffer lies can cost 10%.* Prefill fell from 49.8 to 45.0 tok/s when the lab image grew past a page: `.bss` moved 4 KiB against the arena, and with it the batch's digits against the eight rows of weights the kernel keeps beside them, which are exactly 8 KiB, one way of the L1 cache, so the two always met in the same sets. The branch pins the digits at a measured place within 64 KiB (`lab/head2/scan-*.out`). The kernel on main is not exposed in this way: its rows are 1,088 bytes, so they fall differently against its buffers every row, and decode has stayed within 0.02 tok/s across images of different sizes.
- *Measured and not worth building.* Skipping zero activations: under 5% of them are zero. Guessing the next token from the text so far and verifying two tokens in one pass over the weights: right for 14% of tokens on ordinary replies (46% to 64% on a 2,000-token reply that repeats itself), which is 5 to 7% of decode, and only with row-scaled decode, where a second token in a pass is nearly free; with the kernel on main a second token costs half a pass more.

*Open.* 1560 MHz memory is still not tried.

**1608 MHz at 1.050 V does not hold (8 Dec 2026).** Log: `tests/logs/2026-12-08-clock-1608-v105.log`. Asked for by Tim Ellis. Nothing in the tree changed: the image of tag `head2` from RAM, its PLL word patched to 1608 MHz (`0x7fff1043`), and the cores' supply raised from U-Boot before each boot (`regulator dev vdd_cpu; regulator value 1050000`), as on 7 Dec. SCLK 1608 MHz, ACLK 804; memory at 1332 MHz.

| Run | Result |
| --- | --- |
| `/bench`, 3 times in one boot | Prefill 24.27 tok/s, decode 12.88 or 12.89, all three the reference tokens |
| After `/reboot` | `regulator status`: 1.000 V again; a reset undoes the setting |
| `/bench`, meant to be 100 times in one boot | Benches 1 to 12 and 14 to 19 the reference tokens at 24.27 to 24.29 and 12.88 or 12.89. Bench 13 gave a different reply, 52 tokens, the same as the reference for 19 tokens and then not: a wrong result with no trap. Bench 20 printed the prompt's tokens and nothing more: the board hung in that prefill, about 100 s of generation into the boot |

So the rate that is 12% of prefill and 2.6% of decode faster computes wrongly within two minutes at this voltage, on this board in open air. The two benches of 7 Dec at this setting were too few to show it. The chip's temperature is not read, so whether it is heat is not known; the three benches of the first boot, from a cooler start, were right. Nothing above 1.050 V has been tried, and 1800 MHz hung at once on 7 Dec. 1416 MHz at U-Boot's 1.000 V stays the image's rate. The board was left hung and needs its power cycled.

**1560 MHz memory is slower, not faster (8 Dec 2026).** Log: `tests/logs/2026-12-08-ddr-1560.log`. Asked for by Tim Ellis. The image of tag `head2` from RAM, 1416 MHz cores at 1.000 V. Only a comment in `drivers.s` changed in the tree; the card's loader block was changed and changed back.

*The write.* As on 7 Dec, from U-Boot's prompt: the 120 sectors read into RAM (`crc32` `73f1e5f0`, the 1332 MHz block), 68 `mw.b`, `crc32` `4e6195cb` (the 1560 MHz block built on the host on 7 Dec), `mmc write`, a read back with the same sum, `reset`.

| Step | Result |
| --- | --- |
| The blob at 1560 MHz | Trained: `change to: 1560MHz(final freq)`, DDR PLL 780 MHz. U-Boot ran, and the model loaded from the card summed right (`2e1495b4`), at both boots that loaded it |
| The memory port as the blob leaves it | `CRU_CLKSEL_CON10` reads 1: half the DDR's clock, 390 MHz |
| The image as built (the port undivided, 780 MHz) | Hung after U-Boot's `Starting kernel ...`, before the banner. Power cycle |
| The image with that one word patched in RAM to leave the port at 390 MHz (`mw.l 0x00280798 0x00030001`) | `/bench` three times: prefill 21.04 tok/s, decode 9.29, the reference tokens each time |
| The card back at 1332 MHz (the same steps, sums `4e6195cb`, `73f1e5f0`, `73f1e5f0`) | Trained to 1332 MHz; `/bench` three times: 21.68 and 12.56, the reference tokens, as before |

So the memory itself takes 1560 MHz, and the port the chip reads it through does not follow: undivided, at 780 MHz, the board hangs at `board_init`'s write, and the only other choice the divider gives is half, 390 MHz, where decode is 9.29 tok/s against 12.56 with the DDR at 1332 MHz and the port at 666. The port's limit on this board is somewhere above 666 MHz and at or below 780. 1332 MHz memory with the port undivided stays. An image as built must not be booted from a card set to 1560 MHz: it hangs.

*Open.* A DDR clock between the two, with the port undivided between 666 and 780 MHz, is not tried: Rockchip gives no blob for one, so `lp4_freq` would be a value its blob was not built for, and a blob that fails to train needs the card in a reader.

**The NPU from our own code (8 Dec 2026).** Log: `tests/logs/2026-12-08-npu-lab.log`. Asked for by Tim Ellis. Nothing in the image touches the NPU: these are runs of a lab build, main's image plus a routine in `/bench` that works through a script left in RAM from U-Boot (register writes and reads, an NPU task from a register list with a one-second timeout, a CRC-32 of its output). The lab build and its tools are on the branch `lab/rowq`, in `lab/npu/`. Memory at 1332 MHz, cores at 1416 MHz. The first lab image trapped before it reached the NPU, from a wrong branch in the lab routine; that run is in the log too.

*It runs.* With the domain powered and its bus active (the two writes of 7 Dec), a task starts with six writes to the sequencer at `0xFDE4_0000`, as the vendor driver does it: the list's address to `0x10`, its length (116 for 113 entries and a tail of four) to `0x14`, `0x300` to `0x20` and `0x24`, `0x7001` to `0x30`, 0 to `0x34`, then 1 and 0 to `0x08`. It is done when `0x2C` shows bit 8 or 9. No IOMMU is set up: the addresses in the list are physical, below 4 GB. Every result below was compared with the same sums on the host, as a CRC-32 of the whole output; the weights and vectors were bytes of the model as it lies in RAM.

| What | Result |
| --- | --- |
| The list | Rockchip's 113 register writes, as traced on 7 Dec, with the values that follow the shape worked out from the seven traces and from the runs here |
| Layouts | Vectors: plain, M rows of K int8. Results: plain, M rows of N int32. Weights: groups of 16 rows, and in a group the rows' 32-byte blocks in turn (`[N/16][K/32][16][32]`). Rockchip's header describes other layouts for the vectors and results; with these register values the NPU takes plain ones |
| More than one vector | `0x3010` is (M - 1) << 16, `0x4038` is N/2 - 2 in both halves, `0x107C` is K/8, `0x1040` gives the vectors one of the buffer's eight 32 KiB banks for each 32 KiB of M x K and the weights the rest. Any of these wrong and the task never ends |
| A task that never ends | The NPU takes no further task. Its two resets (`0xFDD2_0408`, bits 11 and 12, set and cleared) bring it back. The same resets in the middle of a running task do not: every task after that timed out, until the next boot |
| Vectors further apart than K | Lines 4096 bytes apart (`0x107C` = 512) for K of 1024 and 3072: right, and as fast |
| Burst lengths (`0x1078`, traced as `0x171C07`) | Longer ones stall it or give wrong sums; shorter (`0x131C03`) is right and 3% slower |
| Rows in one task | 8192 runs, 12288 does not |
| Several tasks from one start | A list's tail can name the next list (its address at `0x10`, 116 at `0x14`, both with target `0x0101`) and `0x30` the number of tasks. A list that names itself ran 2962 times in a row |
| Its clock | U-Boot leaves 600 MHz. With `CRU_CLKSEL_CON07` switched to the half divider, 800 MHz by the clock tree, every time was the same to 0.2% |

*How fast.* One task, the mean of 5 or 10; the cores idle.

| Vectors x K, weights K x N | Time | Weights read per second |
| --- | --- | --- |
| 1 x 64, 64 x 32 | 2.9 us, with the six writes and the wait | |
| 1 x 1024, 1024 x 3072 (3 MB) | 0.714 ms | 4.4 GB |
| 2, 4, 8 x 1024, the same weights | 0.728, 0.751, 0.775 ms | |
| 16, 32, 64 x 1024, the same weights | 0.853, 1.020, 1.38 ms | 3.7, 3.1, 2.3 GB |
| 1 and 16 x 1024, 1024 x 6144 | 1.43 and 1.70 ms | 4.4 and 3.7 GB |
| 16 and 32 x 2048, 2048 x 1024 (2 MB) | 0.541 and 0.617 ms | |
| 8, 16, 32 x 3072, 3072 x 1024 (3 MB) | 0.749, 0.796, 0.888 ms | |
| 2 x 3072, 3072 x 3072 (9.4 MB) | 2.15 ms | 4.4 GB |

So the NPU reads weights at 4.4 GB/s whatever its clock, and a further vector over the same weights costs it almost nothing: 32 vectors take 1.4 times as long as one. The cores' kernel reads weights at about 7 GB/s for one vector, and each further vector of a prompt batch costs it 0.4 of the first.

*Beside the cores.* The NPU ran one task over and over while `/bench` ran, in two runs: the 9.4 MB task with two vectors, and a 6.3 MB task with sixteen (16 x 1024, 1024 x 6144, 1.70 ms alone).

| | Cores alone | Beside the two-vector task | Beside the sixteen-vector task |
| --- | --- | --- | --- |
| Prefill (tok/s) | 21.69 | 20.19 | 19.87 |
| Decode (tok/s) | 12.56 | 8.48 | 8.91 |
| NPU, weights read over the whole bench (GB/s) | | 3.7 (4.4 alone) | 2.1 (3.7 alone) |

Decode alone reads about 7.1 GB/s. Beside the two-vector task the cores read about 4.8 GB/s and the NPU 3.7, 8.5 GB/s together, a fifth more than the cores get alone. Beside the sixteen-vector task the cores read about 5.0 and the NPU 2.1, no more together than the cores alone. The NPU's figure is a mean over prefill and decode, which were not timed apart, so what memory gives the two together is between nothing and a fifth more, by the task.

*What it could do.* Nothing that keeps the reference tokens. The NPU returns one integer sum for a row. The shipped arithmetic, upstream's, converts eight sums of four products to float in each 32-weight block, each with the block's scale, so the NPU would have to return as many numbers as there are weights. With the row-scaled weights that are set aside (one scale a row, on `lab/rowq`), its sum is the row's result, the same integer the cores' row-scaled kernel computes:

- For the prompt, the NPU alone would take the matmuls of a batch of 8 tokens (16 digit vectors) in about 115 ms, of 16 tokens in about 135 ms, where the cores' row-scaled kernel takes an estimated 110 ms for 8 tokens. Sharing each matrix between the two, an estimate of 75 to 100 tok/s against 49.9 for the cores' row-scaled kernel and 21.7 for main. Built since: 96.7, in the next entry.
- For decode, the most the extra memory could give is 14 to 15 tok/s against 12.56, and the second run above says it may be nothing; also with row-scaled weights only. Built since: 13.2, in the next entry.

**The NPU in prompt processing, on the lab branch (8 Dec 2026, evening).** Log: `tests/logs/2026-12-08-npu-lab.log`, runs `n7a1` to `n7t2`. Asked for by Tim Ellis ("lets try the prefill"). Nothing of it is on main: it is the top commit of `lab/rowq` (`npu.s`, `npu-list.inc`, and hooks in `smp.s`, `engine/rowq.s` and `kernel.s`), and it needs the row-scaled weights that were set aside, so its replies are that build's, not the reference tokens. Memory at 1332 MHz, cores at 1416 MHz.

*What it does.* At start-up the NPU is powered and each layer's four matrices are kept a third time, 420 MB in the NPU's layout at `0x4000_0000`, below 4 GiB where it can read them. For a matmul over a batch of prompt tokens the NPU takes the matrix's first rows and the cores' row-scaled kernel the rest, at the same time. A token's two digits are two int8 vectors to the NPU, which returns their two integer sums for each row; the cores then convert those with the instructions their own kernel ends on. So a row's result is the same bits whoever computes it, and the split does not change a reply. The split looks after itself: each kind of matrix keeps, for each batch size, how many 64ths of its rows the NPU takes, one more after a matmul the NPU finished first and one fewer after one the cores did. If a task does not end within about 0.1 s the NPU is reset and left alone, and the cores compute its rows. Decode steps do not use it (in the builds measured first).

*Checked.* A check build has the cores compute every row and compares each NPU result with theirs, bit for bit, over 25 prompts of 13 to 37 tokens and a `/bench`:

| Build | Batch sizes | NPU tasks | Results compared | Different | Replies equal to the host build's |
|---|---|---|---|---|---|
| Batches up to 16 (`n7k2`) | 8 to 16 | 5,936 | 139,991,040 | 0 | 25 of 25 |
| Batches up to 32 (`n7s1`) | 13 to 32 | 3,472 | 206,648,064 | 0 | 25 of 25 |

In every other run named here the `/bench` reply was the host's row-scaled reply, and no task was lost. QEMU has no NPU, so none of this runs in the test double: the virt image and the host test driver are built without it and still give the row-scaled replies.

*Measured.* `/bench`, a prompt of 25 tokens:

| Build | Prompt (tok/s) | Decode (tok/s) |
|---|---|---|
| main | 21.7 | 12.56 |
| Row-scaled prompt, cores only (earlier entry) | 49.9 | 12.56 |
| With the NPU, batches up to 16 (13 + 12 tokens), 40 of 64 rows to the NPU | 79.9 | 12.55 |
| With the NPU, one batch of 25, 40 of 64 | 88.5 | 12.57 |
| The same, 46 of 64 | 95.2 | |
| The same, the split adapting | 96.3 to 96.7 | 12.56 |
| The same, decode steps through the NPU too (`n7r1`) | 96.5 to 96.7 | 13.17 to 13.20 |

With a fixed split and batches up to 16, 28, 34, 40, 46, 52 and 58 of 64 rows gave 69.4, 76.8, 79.9, 76.7, 72.2 and 68.5 tok/s; with one batch of 25, 46, 50, 54 and 58 gave 95.2, 94.8, 92.2 and 89.8. A larger batch suits the NPU, which takes a further vector almost for nothing; raising the batch limit to 32 needed one table in the lab kernel sized by it. By prompt length, one batch each: 13 tokens 80.9 tok/s, 16 tokens 89.3, 21 tokens 93.4, 25 tokens 96.4, 32 tokens 99.7; 33 to 37 tokens, two batches, 88.1 to 89.6.

Where the 258.6 ms of the 25-token prompt go (`n7q1`): the matmuls shared by cores and NPU 139.7 ms, waiting for the NPU after the cores 1.7, converting its sums 26.2, quantising the vectors 13.5; outside the matmuls, the q and k norms, rotation and cache copy 19.4, attention 19.0, SiLU 20.9, the two input norms 6.0, and about 12 for the embedding rows and the last token's output layer. The 59 ms of q/k, attention and SiLU are one small job per token on the pool, or one core alone; they have not been reworked.

*Decode.* With decode steps row-scaled too and sharing each matrix with the NPU (two vectors a task, 5,600 tasks a `/bench`), 13.2 tok/s against 12.56. The reply is then a third one: 47 tokens, equal to the host build's with the same arithmetic.

*What adopting it would take.* A decision that replies may differ from the reference tokens (the row-scaled weights; set aside on 8 Dec). Recorded exceptions to the design rules: a second matmul path and a device with no test double (rule 3), a register list of 113 values traced from Rockchip's closed library in the image (rules 1 and 7), and results that can only be verified on the board (rule 8). `npu.s` is 2,656 bytes with the list, and its hooks in the pool and the kernel a few hundred more; the lab image with the row-scaled kernel and the NPU is 24,020 bytes against main's 17,860. Fixed addresses in the low bank for its buffers, which the lab build takes without asking the memory map; start-up converts another 420 MB, not timed.

**Decided: the NPU and row-scaled weights, for the prompt and for decode (8 Dec 2026, night).** Decided by Tim Ellis on 8 Dec 2026, in these words: "log the different paths and the one we are taking - which is 'the same, decode steps through the NPU too' then tag and make it so". The tag `npu-chosen` marks this entry; the code follows it on main. The paths that were open, all measured on this board with memory at 1332 MHz and the cores at 1416 MHz, `/bench`:

| # | Path | Prompt (tok/s) | Decode (tok/s) | Replies | Where it stands |
|---|---|---|---|---|---|
| 1 | Upstream's arithmetic throughout, the output layer in two stages (main up to this entry; tags `head2`, `ddr1332-kept`) | 21.7 | 12.56 | The oracle's tokens | Left behind by this decision. Kept as the verification build of the engine |
| 2 | Prompt batches row-scaled, on the cores | 49.9 | 12.55 | Not the oracle's | Set aside on 8 Dec (earlier entry); `lab/rowq` |
| 3 | Every matmul of the layers row-scaled, on the cores | 49.9 | 12.75 | Not the oracle's | The same. What QEMU and the host tests run under path 6, having no NPU |
| 4 | Path 2 with the NPU sharing each matmul, batches up to 16 tokens | 79.9 | 12.55 | Path 2's | Lab run `n7a1` |
| 5 | Path 2 with the NPU, batches up to 32, the split adapting | 96.3 to 96.7 | 12.56 | Path 2's | Lab runs `n7p1`, `n7t2` |
| 6 | **Path 3 with the NPU: the prompt and decode steps both shared with it** | **96.5 to 96.7** | **13.17 to 13.20** | Path 3's | **Chosen.** Lab run `n7r1` |

Tried for speed on the way and closed: memory at 1560 MHz (trains, decodes at 9.29 tok/s), the cores at 1608 MHz and 1.050 V (a wrong reply and a hang), the NPU with upstream's arithmetic (it returns one sum a row, where that arithmetic needs one for every four weights).

What path 6 gives up, knowingly:

- *The oracle's tokens.* Replies differ from the reference engine's after a few tokens. Measured earlier against the same weights with float activations, on 1,743 positions: upstream's arithmetic is 0.0013 nats of KL divergence from that and picks another top token at 1.15% of positions; every matmul row-scaled, 0.0030 and 2.01%; for scale, the weights rounded to 7 bits, 0.0053 and 3.04%. The model, its file and its weights' first rounding are unchanged; the layers' weights are rounded a second time, to one scale a row, when the image starts.
- *An outside reference for whole replies.* What stands in its place: the engine with upstream's arithmetic in every matmul still matches the oracle byte for byte (a verification build, as `EXACT=1` is for the kernel); the row-scaled kernel matches a numpy statement of its arithmetic byte for byte; whole replies are compared with recordings of this arithmetic made on the host; and on the board a check build compares every NPU result with the cores'.
- *A test double for all of it.* QEMU has no NPU. Under QEMU and in the host tests the cores compute every row, which gives the same bits.

The exceptions to the design rules this needs are recorded as D11 in `docs/DESIGN.md`.

**On main: row-scaled layers and the NPU (8 Dec 2026, night).** Design decision D11, tag `npu-chosen` for the decision and `npu` for this state. Asked for by Tim Ellis ("then tag and make it so"). When this was written the board was off, its card in the reader; the image's first run on the board is the next entry. What had run on the board until then was the lab build it was ported from (`lab/rowq`, the entries above); main differs from it in having the two-stage output layer as well, and in the lab's options and counters being gone.

*What main has now.* `engine/rowq.s`, the row-scaled kernel; `npu.s` and `npu-list.inc`, the NPU, board only; `par_rowq` in `smp.s`; `rowq_init` and the layers' matmuls through it in `engine/transformer.s`; `BATCH` 32 with batches of about one size; `NPU_MEM` kept out of the arena. Described in `docs/DESIGN.md`, sections 4 to 6, 10 and 12.

*Run on the development machine, all passing.*

| Test | Result |
| --- | --- |
| `make test`: kernel vectors, head2 | As before |
| `tests/rowq.py`: the kernel against its arithmetic in numpy | 316 cases natively, 266 on an emulated Cortex-A55, none failed |
| Verification engine (`ROWQ=0`) against the oracle | Five prompts, with the verification and the `sdot` kernel: match |
| Shipped engine against `tests/expected/rowq/` | Five prompts at 1, 2, 3, 4 and 8 threads: match |
| The bench prompt's reply | 47 tokens, the same as the lab build's with decode through the row-scaled kernel, which is what the board gave in run `n7r1` |
| `make BOARD=virt test-qemu` | Five prompts at 1 and 4 cores, one at 7, the console session, the two failure boots: match |
| `make test-serial` | All ten groups, with the 1,000-request soak in 94 s |
| GNU `as` against clang | Same image |

Not run: `make test-a55`, `test-qemu-a55` and `test-serial-a55` (the whole engine on an emulated Cortex-A55).

*The recordings.* The reference replies changed with the arithmetic: `en-concise-64`, the bench prompt, now ends after 47 tokens where the oracle's reply has 53; the two agree for the first 13. The oracle's are kept in `tests/expected/parity/` for the verification engine.

*On the card.* `/llm/image.img` on the card's root partition is this image, 23,716 bytes, and `/llm/image-check.img` the check image, 24,036; both were read back from the card after a remount and are the built files. The image that was there, 13,068 bytes of 7 Dec, is kept on the development machine as `~/radxa3w-card-backup-2026-12-08/image-2026-12-07.img`. The model on the card is unchanged (CRC-32 `2e1495b4`). From U-Boot's prompt:

```
load mmc 1:3 0x00280000 /llm/image.img
load mmc 1:3 0x0a200000 /llm/model.asmbin
load mmc 1:3 0x08300000 /usr/lib/linux-image-6.1.84-10-rk2410-nocsf/rockchip/rk3566-radxa-zero-3w-aic8800ds2.dtb
booti 0x00280000 0x0a200000:265a90c0 0x08300000
```

*At the next power-on.* Done the same evening: the next entry.

**Main's image on the board (8 Dec 2026, 18:00).** Log: `tests/logs/2026-12-08-npu-main.log`, runs `m1a`, `m1c`, `m1s`. Tag `npu`, the image as on the card. The board was powered on with the card in and came up in Radxa's Linux; it was rebooted to U-Boot's prompt from its serial console, and each run loaded the image, the model and the device tree from the card with the four lines of the entry above. In every run U-Boot's CRC-32 of the loaded image was the built file's (`dec699ed`; check image `bbb43c96`), the model's was `2e1495b4`, and 4 of 4 cores came up. Clock word `0x7fff2076` (1416 MHz), memory at 1332 MHz.

| Run | Image | `/bench` | Prompt, tok/s | Decode, tok/s | Reply |
| --- | --- | --- | --- | --- | --- |
| `m1a` | `/llm/image.img` | 3 | 96.47, 96.70, 96.67 | 13.18, 13.20, 13.20 | 47 tokens, the recorded reply, 3 of 3 |
| `m1s` | `/llm/image.img` | 30 | 96.51 to 96.76 | 13.18 to 13.21 | The recorded reply, 30 of 30 |
| `m1c` | `/llm/image-check.img` | 5 | 40.5 to 42.0 | 8.48 | The recorded reply, 5 of 5 |

The check image, in which the cores compute every row and each of the NPU's results is compared with theirs: 28,000 NPU tasks, 103,605,696 results compared, none different, none given up. Its rates are not the image's: the cores do all the work twice over.

So main gives what the lab build gave (96.7 and 13.2), with the two-stage output layer in the same image, and its reply on the board is the host build's recording byte for byte. Before D11, on the same clocks: 21.7 tok/s for the prompt and 12.56 for decode.

Not run on the board: the other four reference prompts, a prompt longer than one batch, a console conversation, and the NPU's give-up path (it has never failed to answer).

**Against Linux on the same board (8 Dec 2026, 18:15).** Log: `tests/logs/2026-12-08-npu-main.log`, from `RUN linux1`; the runs are between `LB-START` and `LB-DONE` for `L1`, `L2-t3` and `L3-1416`. Asked for by Tim Ellis. Nothing in the tree changed.

*What ran.* The card's own system, Radxa's Debian 12 with kernel 6.1.84-10-rk2410, booted from the same card, and on it the reference Linux engine: jpr5/llm.asm@251f38d, `aarch64/`, its default fast build, a 64,312-byte static program with no libc (SHA-256 `78b87e10...403b`). It is the engine this port started from, and by its authors' own tables it is level with or ahead of llama.cpp on Arm servers; that is their measurement, not ours. It read `/llm/model.asmbin`, the file our image runs. The command, the bench prompt with the reference's settings:

```
./asm-llm -m /llm/model.asmbin -t 4 -n 64 --print-tokens -p "Explain how a CPU cache works in 3 concise sentences."
```

It chose its kernel `r2pf512` for the Cortex-A55 by itself. The first run, which had to read the model from the card, gave the same figures as the later ones, so the engine's own timing does not include loading. The clocks were sampled 3 s into each run, in decode.

| Run | Linux settings | Cores under load | Memory under load | Prompt, tok/s | Decode, tok/s | Temperature |
| --- | --- | --- | --- | --- | --- | --- |
| `L1`, 6 runs | As it comes: `ondemand`, `dmc_ondemand`, 4 threads | 1800 MHz, 1.050 V | 1332 MHz | 8.83 to 8.93 | 6.54 to 6.60 | 38 °C at the start, 56 °C by the sixth |
| `L2-t3`, 4 runs | The same, 3 threads (the engine's own default for 4 cores) | 1800 MHz, 1.050 V | 1332 MHz | 8.33 to 8.46 | 6.14 to 6.25 | to 58 °C |
| `L3-1416`, 5 runs | `scaling_max_freq` 1416000, 4 threads | 1416 MHz, 0.925 V | 1332 MHz | 8.23 to 8.30 | 6.06 to 6.12 | 56 to 57 °C |

All 15 replies were the same 63 tokens, the ones this build of the engine gives on the development machine.

*Against the image* (run `m1s` above: 30 benches, prompt 96.51 to 96.76 tok/s, decode 13.18 to 13.21, cores at 1416 MHz and 1.000 V, memory at 1332 MHz):

| Compared with | Prompt | Decode |
| --- | --- | --- |
| The reference engine, Linux as it comes (`L1`) | 10.9 times as fast | 2.0 times |
| The reference engine at the image's core clock (`L3-1416`) | 11.7 times | 2.2 times |
| llama.cpp, Linux as it comes (`C1`, `C3`; next entry) | 2.6 times | 2.1 times |
| llama.cpp at the image's core clock (`C2-1416`) | 3.2 times | 2.2 times |

For the 25-token prompt that is 0.26 s before the first token where the reference engine takes 2.8 s and llama.cpp 0.67 s. The reference engine takes a prompt one token at a time; llama.cpp takes it as a batch, which is why it is four times as fast there and no faster in decode.

*What the difference is, and is not.* Linux itself costs little: the first image that ran on this board, the plain port of the same arithmetic, gave 7.55 and 5.53 tok/s at 1416 MHz with the memory at 1056 MHz, about where the Linux engine is with the memory at 1332. The rest was gained after that, and it is in this log: the memory port's clock undivided and the memory at 1332 MHz under our own control, a decode step's rows shared out by memory bank, the prompt taken in batches, the output layer in two stages, and the layers row-scaled and shared with the NPU. Some of these need no operating system to be absent; some (the bus dividers, the NPU driven from a register list) are things Radxa's kernel does not do.

*Not like for like, and to be read with the figures.*

- The replies differ. The Linux engine computes upstream's arithmetic and gave 63 tokens; the image computes the layers row-scaled (D11) and gave 47. Rates are per token, so they compare; the texts do not.
- The Linux engine uses the four cores only, and takes prompt tokens one at a time. No program was run under Linux that uses the NPU for this model.
- Linux runs the cores at 1.050 V and 1800 MHz, which this image does not use (1608 MHz at 1.050 V did not hold under it; entry above). Linux reads the temperature and the image cannot.
- Linux's memory clock follows load: 324 MHz idle, 1332 MHz within the first seconds of a run.

*Not run.* llama.cpp was not run in this entry; it is the next one. Our own engine as a Linux program on the board. Power drawn, under either.

*How it was done, for a repeat.* The board came up in Linux, was logged into on the serial console, and the program and a 15-line script were sent down that console as hex lines with a CRC each (`put.py`, `r.py`, `lb.sh`, `lin.py`, kept outside this repository in `llm.asm-refs/linux-bench/`). Hex, because the first try in base64 happened to spell `fiq`, which drops Rockchip's console into its kernel debugger; `console` leaves it, and that episode is in the log. `/home/radxa/asm-llm` and `/home/radxa/lb.sh` are still on the card.

**llama.cpp on the same board (8 Dec 2026, 19:10).** Log: `tests/logs/2026-12-08-npu-main.log`, from `RUN llama1`; runs `C1`, `C2-1416`, `C3` between `LB-START` and `LB-DONE`. Asked for by Tim Ellis ("add in llama.cpp to benchmarks"). Nothing in the tree changed.

*What ran.* llama.cpp at commit `0a59041` (8 Dec 2026), built on the development machine as static programs for the board's cores: `-march=armv8.2-a+dotprod+fp16`, tuned for the Cortex-A55, CPU backend only, OpenMP, no GPU. The model is Qwen's own `Qwen3-0.6B-Q8_0.gguf` from Hugging Face (639,446,688 bytes, SHA-256 `9465e63a...b031`): the same model and quantisation as our `.asmbin`, a separately made file. Both went to the card as `/llm/llama/`, by the card reader, and their hashes were checked again under the board's Linux. Same system as the entry above: Radxa's Debian 12, kernel 6.1.84-10-rk2410, `ondemand` and `dmc_ondemand`.

Two measurements, each at 4 threads:

- *The bench prompt.* `llama-completion -f prompt.txt -n 64 -t 4 -c 2048 --temp 0 -no-cnv`, where `prompt.txt` is the chat-templated prompt with thinking off. llama.cpp's tokenizer turns it into the same 25 tokens the image is given, id for id.
- *llama.cpp's own benchmark.* `llama-bench -t 4 -p 25 -n 64`, 25 prompt tokens and 64 generated, five repetitions (three in `C3`).

| Run | Cores under load | Memory under load | Bench prompt: prompt, tok/s | Bench prompt: decode, tok/s | `llama-bench` pp25 | `llama-bench` tg64 |
| --- | --- | --- | --- | --- | --- | --- |
| `C1`, 5 runs | 1800 MHz, 1.050 V | not caught (below) | 35.58 to 37.77 | 6.36 to 6.45 | 37.46 ± 0.48 | 6.62 ± 0.01 |
| `C3`, 3 runs | 1800 MHz, 1.050 V | 1332 MHz | 37.23 to 37.70 | 6.39 to 6.43 | 38.05 ± 0.08 | 6.62 ± 0.01 |
| `C2-1416`, 5 runs, `scaling_max_freq` 1416000 | 1416 MHz, 0.925 V | 1332 MHz | 28.94 to 30.22 | 6.03 to 6.07 | 29.76 ± 0.66 | 6.20 ± 0.01 |

All 13 replies were the same 63 tokens' text, cut by the 64-token limit; it is llama.cpp's own reply, different from the reference engine's and from the image's. Each start of `llama-completion` took 7.8 to 8.4 s before the prompt ("load time", with the model already in the page cache), which is not in its rates. The temperature went from 30 °C to 61 °C over the runs.

In `C1` the clocks were sampled 6 s into each run, which is still inside that start, and read 324 MHz for the memory; `C2-1416` and `C3` sampled at 14 s, in decode, and read 1332 MHz every time. `C1` and `C3` agree, so `C1` ran at 1332 MHz as well.

*Against the image* (run `m1s`: prompt 96.51 to 96.76 tok/s, decode 13.18 to 13.21, cores at 1416 MHz and 1.000 V, memory at 1332 MHz):

| Compared with | Prompt | Decode | First token of the bench prompt |
| --- | --- | --- | --- |
| llama.cpp, Linux as it comes | 2.6 times as fast | 2.1 times | 0.26 s against 0.67 s |
| llama.cpp at the image's core clock | 3.2 times | 2.2 times | 0.26 s against 0.83 s |

*The two Linux programs.* In decode they are level: 6.4 tok/s for llama.cpp and 6.6 for the reference engine on the bench prompt, and llama.cpp's own benchmark gives 6.62. Both wait on memory there, as the plain port of this image did. In the prompt llama.cpp is four times the reference engine (37 against 8.9), because it takes the prompt's tokens through each matrix together and the reference engine one at a time. This image's batched prefill of 7 Dec does the same; the row-scaled kernel and the NPU are what take it from there to 96.7.

*To be read with the figures.*

- The three replies differ: the image's arithmetic (D11), the reference engine's, and llama.cpp's are three different roundings of the same model. Rates are per token.
- llama.cpp used the four cores only. Its Vulkan backend on the board's Mali G52 was not built or tried, and no Linux program was run that uses the NPU for this model.
- The image's 13.2 tok/s decode is with the cores at 1416 MHz; Linux's figures at 1800 MHz have 27% more core clock and are still half.

*Not run.* Other thread counts for llama.cpp; other quantisations; its Vulkan backend; our own engine as a Linux program on the board; power drawn.

*For a repeat.* The build, the model and the script (`llb.sh`) are on the card in `/llm/llama/`, and kept on the development machine in `llm.asm-refs/linux-bench/` (`llama/`, `gguf/`). `sudo sh /llm/llama/llb.sh TAG RUNS THREADS` under the board's Linux.

**A card without Linux (8 Dec 2026, 19:50).** Asked for by Tim Ellis ("prepare this for clean distribution without linux ... so others can plug and play with the card"). No serial log: nothing of this has run on the board yet.

*First, on the Linux card.* `/boot/extlinux/extlinux.conf` on the card was given a first entry, the default, that loads `/llm/image.img` as the kernel and `/llm/model.asmbin` as the initrd with the device tree used all day; Debian is entries 2 and 3 and the menu waits 3 s. The file as it was is beside it as `extlinux.conf.before-llm` and on the development machine. Not booted: the card stayed in the reader.

*Then the image.* `tools/mkcard.py`, `sdcard/extlinux/extlinux.conf`, `sdcard/README.txt` and `make card`; what the image holds is in "The card" above. Checked on the development machine:

| Check | Result |
| --- | --- |
| `sgdisk -v` | No problems; one partition, sectors 32768 to 1323007, attribute flags 4 |
| `fsck.vfat -n` on the partition | Clean; 7 entries, 157,148 of 160,960 clusters used |
| The kernel's own FAT driver, the image on a read-only loop device | Mounts as `LLMASM`; all five files compare equal to their sources, names and sizes as written |
| Boot loader area | Sectors 64 to 183 have the CRC-32 of the 1332 MHz block that is on the working card (`73f1e5f0`); sectors 184 to 32767 equal Radxa's image |
| Built twice | The same bytes |

*What is not known until a card is written and booted.* Whether Radxa's U-Boot takes the partition (it scanned only the two flagged partitions of the Linux card, so the flag is set here), finds `/extlinux/extlinux.conf` at the top of a FAT partition, and boots the entry without a menu; how long it takes to read the model from FAT; and whether anything in the day's boots depended on a file elsewhere on the Linux card. The extlinux route itself, as against commands typed at U-Boot's prompt, has not been taken with our image at all.

**The card boots by a script, on settings every board can take (8 Dec 2026, 22:00).** Log: `tests/logs/2026-12-08-npu-main.log`, from the first `Retrieving file: /extlinux/extlinux.conf` to the end; runs `u1` to `u19` (no `u14`). Asked for by Tim Ellis: "put it on the card for testing", and "this needs to work as a redistributable image that works on any of these boards". The card image of the entry before was written to the card with `dd` in a reader, by that instruction, and read back equal.

*The first boots stopped in the image.* U-Boot took the flagged FAT partition, found `/extlinux/extlinux.conf`, read the model in 53.4 s (11.5 MiB/s; 147 s from the Linux card's ext4), the image and the device tree, started the image, and the image printed `fatal: not a complete .asmbin v2 Qwen3 Q8_0 model` and halted. What was found at U-Boot's prompt, a power cycle after each halt:

| Run | What | Result |
| --- | --- | --- |
| `u2`, `u3` | The three files loaded by hand, their CRC-32, and `booti 0x00280000 0x0a200000:265a90c0 0x08300000` | Model `2e1495b4`, image `dec699ed`, device tree `6acbe00b`, all as built; the image starts and answers |
| `u4` | `sysboot` on the card's `extlinux.conf` | The same `fatal` |
| `u5` | The environment after the menu's loads | `filesize=0x5ca4`: this U-Boot writes sizes with `0x` in front |
| `u7`, `u8` | The loads by hand, the model's size saved with `setenv llm_size ${filesize}` and given to `booti` | `llm_size=0x265a90c0`; the image starts |

U-Boot's menu code (`cmd/pxe.c`, `label_boot`) builds the initrd argument with `strncat(bootm_argv[2], env_get("filesize"), 9)`: nine characters, which was eight digits before sizes had `0x` in front. `0x265a90c0` becomes `0x265a90c`, 38 MiB, and `model_init` rightly refuses a model whose header says 614 MiB. Any initrd of 256 MiB or more is cut this way, so `extlinux.conf` cannot carry our model on this U-Boot. `scan_dev_for_scripts` runs a `boot.scr` from the same partition when no `extlinux.conf` is there, and a script can pass the size itself.

*The script.* `sdcard/boot.cmd`, wrapped by `tools/mkcard.py` with the 64-byte header `mkimage -T script` writes (`file` reads it as a U-Boot script; the host has no `mkimage`). `sdcard/settings.txt` takes the place of the menu's `append` line: the script imports it with `env import -t -r`, so its one line is `bootargs=...`. `sdcard/extlinux/` is gone. The addresses are written out in the script: they are this U-Boot's own, and mainline's defaults would put a 614 MiB model across the device tree. Before the card was written again, the wrapped script was typed into RAM at `0x00c00000` (`u10`: 361 `mw.l`, CRC-32 `6205ea1f` as on the host) and run with `source` under the variables the card scan sets (`u11`): no `settings.txt` on that card, so `threads=4`; the model, the image and the device tree read; the regulator set; the image at its prompt.

*Rockchip's figures, from the board's device tree* (`opp-table-0`, `npu-opp-table`, `dmc-opp-table` in Radxa's `rk3566-radxa-zero-3w-aic8800ds2.dtb`). The kernel sorts chips into four grades by a ring oscillator's count and gives each its own voltage:

| Cores at | Slowest grade | | | Fastest grade (this unit) |
| --- | --- | --- | --- | --- |
| 1104 MHz | 0.900 V | 0.850 | 0.850 | 0.850 |
| 1416 MHz | 1.025 V | 0.975 | 0.950 | 0.925 |
| 1608 MHz, not on every chip (`opp-supported-hw` `0xf9` against `0xfb`) | 1.100 V | 1.050 | 1.025 | 1.000 |
| 1800 MHz, not on every chip | 1.150 V | 1.100 | 1.075 | 1.050 |

All rows allow up to 1.150 V, and 75 mV more is asked below 0 °C. So U-Boot's 1.000 V is 25 mV short of the table at 1416 MHz for the slowest grade, and the image cannot tell the grade. The script sets 1.025 V with U-Boot's `regulator dev vdd_cpu; regulator value 1025000` (`u9`: `regulator status` 1,000,000 uV before and 1,025,000 after); that is inside the table for every grade, and it changes no rate (`u11` below). The NPU's 600 MHz is 0.850 V in its table for every chip and its supply, `vdd_gpu`, is at 0.9 V from U-Boot. The memory's table has one entry, 1560 MHz, not for every chip; what Radxa ships is the DDR set-up's 1056 MHz.

*What the settings cost on this unit.* `/bench`, tok/s, every reply the same 47 tokens as in `m1s`. The cluster's divider was patched in RAM (`mw.l 0x002807a8 0x830f0001`), which makes the loaded image byte for byte the one now built (CRC-32 `ee0b29df`; with the word put back, `dec699ed`).

| Run | Memory | Cluster's clock | Cores' supply | Prompt | Decode |
| --- | --- | --- | --- | --- | --- |
| `m1s` (earlier today) | 1332 MHz | 1416 MHz, undivided | 1.000 V | 96.5 to 96.8 | 13.18 to 13.21 |
| `u11`, 3 benches | 1332 MHz | undivided | 1.025 V | 96.5 to 96.7 | 13.18 to 13.21 |
| `u12`, 3 | 1332 MHz | 708 MHz, Rockchip's | 1.025 V | 89.9 to 90.8 | 11.84 to 11.85 |
| `u18`, 3 | 1056 MHz, Radxa's | undivided | 1.025 V | 85.1 to 85.7 | 10.82 to 10.83 |
| `u19`, 5: the card as built | 1056 MHz | 708 MHz | 1.025 V | 79.5 to 79.8 | 10.27 to 10.28 |

Against this unit's fast settings the card's are 18% slower on the prompt and 22% in decode.

*The memory set-up back to Radxa's.* From U-Boot's prompt as on 7 Dec, with Tim Ellis's approval at the time: the 120 sectors read (`u13`: `73f1e5f0`, the 1332 MHz block), 78 `mw.b`, `15387d33`; written and read back with the same sum (`u16`); after a reset the blob trains to 1056 MHz (`u17`). `mkcard.py` no longer replaces the block, and its `--ddr` option is gone: the loader area copied from Radxa's image has the stock one.

*In the tree.* `drivers.s`: the cluster's divider word, `0x830f0000` to `0x830f0001`, and its comments; the image is the same 23,716 bytes, per file as in the size table. `tools/mkcard.py`, `Makefile`, `sdcard/boot.cmd`, `sdcard/settings.txt`, `sdcard/README.txt`. The fast settings are tag `npu` and the 1332 MHz block kept in `llm.asm-refs/radxa-image/ddr-test/`.

*The card as built, with no one typing.* `make card` (SHA-256 `b66c7621...3930`) written to the card in a reader with `dd` and read back equal, the card put in the board, the power turned on, and nothing sent to the board until the prompt (the end of the log, after `u19`):

| | |
| --- | --- |
| Memory | Trained to 1056 MHz |
| U-Boot | `Found U-Boot script /boot.scr`; `settings.txt` read, 19 bytes; the model in 53.4 s; the regulator set |
| Power-on to `Starting kernel ...` | 57.3 s by U-Boot's own count, 53.4 of them reading the model; the banner and `asm-llm>` follow within a second, 4 of 4 cores |
| `/bench`, 5 times | Prompt 79.4 to 79.9 tok/s, decode 10.27 to 10.28; the same reply each time |

*Not done.* A second board, a 4 GB board, a board with a loader on its eMMC. A soak at these settings (the long ones were at 1332 MHz and 1.000 V). The check image (`NPU_CHECK=1`) at these settings. Editing `settings.txt` on a card and booting it.

*Tests.* `make test test-qemu` on this tree: every suite passed (the QEMU image has no board clock code and is unchanged).

**Decided: the card carries the fast settings (8 Dec 2026, 22:30).** Log: `tests/logs/2026-12-08-npu-main.log`, its end, after the boot of the entry before. Shown the table of the entry before and asked which settings the card should carry, Tim Ellis answered "fast obviously". Tag `card-stock` marks the commit with Rockchip's settings.

*In the tree.* `drivers.s` has the cluster's divider word back at `0x830f0000`, undivided, and comments for the script's 1.025 V; the image is byte for byte tag `npu`'s again (CRC-32 `dec699ed`, 23,716 bytes, per file as in the size table). `make card` puts the 1332 MHz block in the loader again (`mkcard.py --ddr`). The script, `settings.txt` and the 1.025 V stay. `sdcard/README.txt` says what is outside Rockchip's settings and what the sign of trouble is.

*The card as built, with no one typing.* `make card` (SHA-256 `c8393c2d...b459`), written in a reader with `dd` and read back equal, then power on:

| | |
| --- | --- |
| Memory | Trained to 1332 MHz |
| U-Boot | `Found U-Boot script /boot.scr`; `settings.txt` read; the model in 53.4 s |
| Power-on to `Starting kernel ...` | 57.3 s by U-Boot's count; then the banner, 4 of 4 cores, `asm-llm>` |
| `/bench`, 5 times | Prompt 96.5 to 96.8 tok/s, decode 13.18 to 13.21; the same reply each time |

*Tests.* `make test test-qemu`: every suite passed.

*Not done.* As the entry before: another board, a soak with the supply at 1.025 V (the long ones were at 1.000 V), the check image booted from this card, an edited `settings.txt`.

**The LLM port on the board (8 and 9 Dec 2026).** Logs: `tests/logs/2026-12-08-llm-port.log` and `tests/logs/2026-12-09-llm-port.log` (the host's side of the port), `tests/logs/2026-12-08-llm-port-console.log` (the console), and runs `u20` to `u24` at the end of `tests/logs/2026-12-08-npu-main.log`. Asked for by Tim Ellis ("so the LLM port does not work for its intended purpose? can we fix that?"). Until now the port had run only in QEMU: on the board nothing came out of header pins 16 and 18.

*What was missing.* Read from U-Boot's prompt (`u20`): UART4's bus and baud clocks are on and its clock is already the 24 MHz crystal (`CRU_CLKSEL_CON58` `0x200b`, gate register 28 zero); the two pins are inputs, pulled down, with no function selected (`GRF_GPIO3B_IOMUX_L` 0, pull register `0xaaaa`), and the chip's choice between UART4's two sets of pins is at the first set (`GRF` `0x30c` 0). So `llm_init` had been setting up a UART whose pins were not connected to it. Set by hand with `mw` (`u21`): function 4 on GPIO3_B1 and B2, bit 14 of `0x30c` for the second set, pull-ups; 115200 baud; then a byte through the UART's own loopback came back (`0x55`, line status `0x61` then `0x60`). The UART's parameter register reads `0x00043ff2`: a 64-byte FIFO.

*In the tree.* `llm_init` in `drivers.s` writes five words before it sets the baud rate: the clock's source and gates, as U-Boot leaves them, so that another boot loader's state does not matter; the pull-ups; the pin set; the pins' function. The places are from Linux's `pinctrl-rockchip.c` and `clk-rk3568.c`. 80 bytes: `drivers.s` 788, the image 23,796. `llm_port=off` skips `llm_init` and leaves the pins as they were. `tests/protocol.py --port DEVICE` runs the checks of the main boot against a board in place of QEMU.

*From RAM first* (`u23`, `u24`): the image typed in at U-Boot's prompt, 2,975 `mw.q`, CRC-32 `32388f62` as built; it boots, and `/bench` is as before (96.5 to 96.7 and 13.18 to 13.21 tok/s).

*Over the wire.* One FTDI FT232R, moved from the console's pins to pin 16 (the board's receive) and pin 18 (its transmit); 115200 baud. `make test test-qemu test-serial` passed on the same tree.

| | 8 Dec, the image from RAM, `threads=4 max_tokens=5` | 9 Dec, the card as built (`make card`, SHA-256 `014e167d...a2ec`) |
| --- | --- | --- |
| `llmserial.py ping` | `READY: protocol 1, 4 threads, context 2048` | The same |
| `llmserial.py ask`, the bench prompt | The console's 47-token reply; 96.40 and 13.02 tok/s | Not run |
| `ready`, `parity` (the five prompts against the recordings) | Pass | Pass |
| `turns` (follow-up, reset, default `max_tokens`, seeded sampling) | Pass | Not run: it needs `max_tokens=5` at boot |
| `cancel` (in decode after 4 tokens; in prefill after 0 and 62 prompt tokens) | Pass | Pass |
| `errors` (5 bad frames, 6 bad types, 6 bad bodies, BUSY twice, the largest request) | Pass | Pass |
| `resync` (zeros, garbage, a cut frame, 280 single-bit flips) | Pass | Pass |
| `fuzz` (400 rounds of bytes, 400 of frames) | Pass | Pass |
| `soak`, 1,000 requests | **Failed**: no frame after about 8 minutes, and none after | Pass: 608 s, no framing error |

*The failed soak was the board losing power, cause not found.* After it the adapter read back its own bytes, first distorted and then exactly, at any baud rate, and the green LED was dark: the board was off, and stayed off across a replug of its supply until the adapter's wires were taken off the header. The adapter's transmit line had been feeding the unpowered board through pin 16. The LED is GPIO0_A0, switched by software, so a dark LED says that no boot loader is running, not that there is no supply. Nothing in the image can cut the power during a soak: `sys_off` and `sys_reset` are called only from the console's `/halt` and `/reboot`. With one adapter the console cannot be watched while the port is in use, so what the board printed, if anything, was not seen.

*What was ruled out.* From the card with the new image, console attached: 250 `/bench` runs back to back, 1,001 s, the cores at the script's 1.025 V; every reply the recorded one, 96.46 to 96.85 and 13.18 to 13.21 tok/s (`2026-12-08-llm-port-console.log`). That is twice the time the first soak ran, at a higher load. Then the second run of the table, 12 minutes on the port, without a fault. So neither the load, the supply voltage nor the port's traffic repeats it; a disturbed supply or wire is the likeliest and is not shown.

*Not done.* `llm_baud=` at another rate; `llm_port=text` on the board; the console and the port in use together, which needs a second adapter; the cause of the power loss.

**Design review (9 Dec 2026).** Asked for by Tim Ellis ("do the design review now"). Sections 4, 5, 10, 11 and 13 of `docs/DESIGN.md` and the board's part of section 9, reworked for this board on 6 Dec and not read by anyone since, were read against the source and the logs of 7 to 9 Dec. By Claude; no person has reviewed them.

*One gap in the design, now closed.* `NPU_MEM` is a fixed address, 528 MiB at `0x3f00_0000`. `kernel_main` kept it out of the arena, and `npu_init` wrote the NPU's copy of the weights there, without anything checking that the loader had not put the model, the device tree or a reservation in it. The card's script keeps clear of it (the model ends at `0x307a_90c0`); a model loaded by hand a little higher would have been overwritten while it was being read. `npu_init` now leaves the NPU off unless the whole range lies in one `/memory` range and no excluded range but its own touches it (96 bytes; `npu.s` 2,328, the image 23,892). Tim Ellis agreed to the check on 9 Dec 2026. It passes the host and QEMU tests, which have no NPU.

*The check on the board* (`tests/logs/2026-12-09-npu-check.log`; the image typed into RAM at U-Boot's prompt, CRC-32 `f86079bb`, 1.025 V, `threads=4`, three `/bench` each):

| Model loaded at | Prompt, tok/s | Decode, tok/s | Reply |
| --- | --- | --- | --- |
| `0x0a20_0000`, as the card's script does (run k1) | 96.49 to 96.82 | 13.17 to 13.20 | As recorded |
| `0x3000_0000`, so that it ends at `0x565a_90c0`, across the NPU's memory (run k2) | 51.82 to 51.88 | 12.25 | As recorded |

The first row is the speed with the NPU, as before the check. The second is the cores computing every row (49.9 and 12.56 were measured for that on 8 Dec, at other settings), with the model intact. U-Boot's own list at boot shows one reservation, `ramoops@110000`, and one range of RAM from `0x0020_0000` to `0xf000_0000` around the NPU's memory. An image without the check was not booted with the model there.

*What had fallen behind, and is corrected in `docs/DESIGN.md`:* the entry sequence lacked `board_init`; the load addresses were the Pi's (the image is loaded at `0x0028_0000` and runs at `0x0040_0000`, the model at `0x0a20_0000`); a test file that no longer exists was cited; the BSS was given as 1.1 MiB and is 2.07; the plans for a 2 GB board predate D11; the UART's FIFO depth, the hardware status of the board's constants and of UART4, and the list of things not yet known were as before the board ran. `docs/PLAN.md` listed a tool that does not exist.

*What the design did not say, and now does.* The clocks the image sets and what the card sets before it, with which of them are outside Rockchip's settings, as a table in section 10 and as decision D12 in section 1 (the decision itself is Tim Ellis's of 8 Dec, "fast obviously"). That the image relies on the card's script for the cores' 1.025 V and for load addresses clear of the NPU's memory. That the LLM port takes header pins 16 and 18 at every boot unless `llm_port=off`; `sdcard/README.txt` says it too, and what to do when a serial adapter keeps the board from starting.

*Left as found.* Sections 6 to 8 and 12 were kept current as the work went and were not read again line by line. `board.inc`'s header and section 10 now agree on how `virt` is selected.

**The card with the checked image (9 Dec 2026).** Log: `tests/logs/2026-12-09-npu-check.log`, runs k3 to k5. The test card was written again with the image of the entry before (CRC-32 `f86079bb`; card image SHA-256 `77433e05...357d`, read back and compared) and booted untouched, the cores at the script's 1.025 V.

| Run | What | Result |
| --- | --- | --- |
| k3 | Power-on from the card; `/bench` 3 times | 57.4 s to `Starting kernel ...`; prompt 96.43 to 96.79 tok/s, decode 13.18 to 13.21; the recorded reply |
| k4 | The check image (`NPU_CHECK=1`, CRC-32 `ad374f53`, 24,196 bytes) from RAM at the card's addresses and voltage; `/bench` 5 times | Each run 5,600 tasks and 19.9 to 20.9 million of the NPU's results compared with the cores': none different, none given up; the recorded reply |
| k5 | The card again, untouched; 158 `/bench` runs back to back, about 11 minutes | Prompt 96.52 to 96.93, decode 13.18 to 13.20; the recorded reply every time. Meant to be 900 runs; stopped at Tim Ellis's word, to start on the serial receive (M8) |

The card's image is the tree's again. Still not done on a card: an edited `settings.txt`.

**M8, as decided (9 Dec 2026).** Tim Ellis: the serial receive is hardened now; the 24-hour soak waits until all other work is done, and may not be run; `npu.s` (28 over its line) and `smp.s` (344 over) stay as they are; the plan's clock and kernel tuning is closed by D10 to D12. The plan offered RTS/CTS or an interrupt-fed ring for the receive. RTS/CTS is not possible on this board: the header carries receive and transmit of UART4 and no flow-control pin of any UART.

**M8: the LLM port's bytes by interrupt (9 Dec 2026, D13).** Logs: `tests/logs/2026-12-09-npu-check.log`, runs k6 to k9. The polled receive of before is tag `rx-polled`.

*Why not flow control.* Radxa's table of the 40-pin header lists receive and transmit of UART2, 3, 4, 5 and 9 and no RTS or CTS of any; the device tree's `uart4m1` group, the one on pins 16 and 18, is two pins.

*Why not more polling.* A throwaway image (the tree at `d9ae619` with a clock read at each job the pool is given; CRC-32 `d028d8c7`; run k6) printed the longest time between two jobs in a turn: 289,016 and 289,625 ticks of the 24 MHz counter in two `/bench` runs, 12.0 ms, ending at the last job of `par_head2`: the output layer's first pass and the scan after it. At 115200 baud 139 bytes arrive in that time, and UART4 holds 64. Polling between jobs would need the engine's longest jobs cut apart for the port.

*What was built.* `llm_init` sets UART4 to interrupt at each received byte and the GIC up for that one interrupt on the boot core; `llm_irq` empties the UART into a ring of 4,096 bytes; `llm_getc` reads the ring. 260 bytes in `drivers.s`, 8 in `boot.s` inside its padding; the image is 24,140 bytes, 248 more. Tim Ellis asked why rule 5 had to give, was shown the two polled alternatives, and decided for the interrupt ("choose more reliable route").

*What U-Boot leaves in the GIC* (run k7, read at its prompt): the distributor on (`GICD_CTLR` 0x12); the boot core's redistributor awake; interrupt 65, GPIO0's, enabled; UART4's interrupt, 152, routed to any core (`GICD_IROUTER` bit 31). So the set-up switches every other interrupt off and routes ours to the boot core.

*Tests.* `make test test-qemu`: all pass (the `virt` image carries the routine and never calls it). `make test-serial`, under KVM with `gic-version=3`: all ten groups, with a new case in `errors`: the largest GENERATE, 2,059 bytes on the wire, sent during a generation is answered BUSY and the generation runs on. `make test-serial-a55`, an emulated Cortex-A55 entered at EL2 as on the board: all ten. One fault found on the way: a store with write-back to a GIC register hangs a KVM guest, which cannot emulate it; the loop now adds to an index.

*On the board so far* (run k8; the image from RAM, CRC-32 `116cf518`, the card's addresses, 1.025 V): boots with the interrupt on and nothing connected to pins 16 and 18; `/bench` three times, prompt 96.48 to 96.77 tok/s, decode 13.18 to 13.20, the recorded reply. The port itself had not yet been used on the board with this image.

*Over the board's wire* (log `tests/logs/2026-12-09-llm-port-irq.log`, runs p1 to p3; the same image in RAM, booted with `threads=4 max_tokens=5`; the one FTDI adapter on pins 16 and 18, so the console was not watched):

| Check | Result |
| --- | --- |
| `llmserial.py ping`, before and after everything else | `READY: protocol 1, 4 threads, context 2048` |
| `ready`, `parity` (the five prompts against the recordings) | Pass |
| `turns` (follow-up, reset, default `max_tokens`, seeded sampling) | Pass |
| `cancel` (in decode after 4 tokens; in prefill after 0 and 62 prompt tokens) | Pass |
| `errors` (5 bad frames, 6 bad types, 6 bad bodies, BUSY three times, the largest request) | Pass. The third BUSY is the new case: 2,059 bytes on the wire during a generation |
| `resync` (zeros, garbage, a cut frame, 280 single-bit flips) | Pass |
| `fuzz` (400 rounds of bytes, 400 of frames, 79 generations) | Pass |
| `soak`, 1,000 requests | Pass: 608 s, no framing error; the same time as the polled image took on 9 Dec |
| `llmserial.py bench`, 64 tokens | The console's 47-token reply; 96.80 and 13.05 tok/s (96.40 and 13.02 with the polled image on 8 Dec) |

*Past the ring* (QEMU under KVM, the `virt-llm` image, by hand with a script that was not kept): 1, 2, 3, 6 and 20 copies of the largest GENERATE written at once during a generation, 2,057 to 41,140 bytes. One copy is answered BUSY. More than the ring holds is answered with one BAD_FRAME, and once with a BUSY as well; each generation ran to its DONE, a PING after it was answered READY, and the next request was served. That is the loss the design states for a host that outruns the ring; at 115200 baud a host should not be able to: by arithmetic, not measurement, a batch of 32 prompt tokens at the bench prompt's 96.7 tok/s is a third of a second between two polls, 3,800 bytes.

So every received byte on the board now comes through the interrupt, and the speed is what it was. Not shown at that point: this image from a card.

*The image before it, against the new case* (same log, runs p4 and p5). Tim Ellis power-cycled the board, so that the card's image started: CRC-32 `f86079bb`, the polled receive, default settings. While U-Boot read the model the adapter read back its own bytes, as it does whenever the board is not driving pin 18; 56 s after the first try the image answered PING. The `errors` group of today's `tests/protocol.py` then failed at the new case and nowhere before it: the largest GENERATE, sent during a generation, drew no ERROR at all, neither BUSY nor BAD_FRAME, before the generation's DONE. The two short frames sent the same way were answered BUSY, and a PING afterwards was answered READY. So the case tells the two images apart on the board, which QEMU cannot show, because its UART holds the sender back.

**Rule 2 reworded (9 Dec 2026).** Tim Ellis: the 40 KB limit is not set in stone, and nothing is to be reported as over it; the guidance is "as minimal as possible to enable optimum performance without losing quality". `docs/PLAN.md` and `docs/DESIGN.md` now say that: no fixed limit, the per-file figures of the design's section 11 are estimates, and a change that adds bytes still says what they buy. `make size` no longer prints a budget, and the size table above has no budget column. Nothing in the build ever failed on size. The image is 24,140 bytes. Entries of this log from before today speak of files over their lines; they are left as written.

**The interrupt-fed image on the card, and an edited `settings.txt` (9 Dec 2026).** Log: `tests/logs/2026-12-09-llm-port-irq.log`, from the line starting `card:` to run p7. `make card` at `d1895a6` (card image SHA-256 `0dd5dfb8...5504`; `image.img` CRC-32 `116cf518`, 24,140 bytes) was written to the test card in a reader with `dd` and read back equal. The card held only the files of the card before it. Then `settings.txt` on the card was edited by hand, as its README says a user may, to `bootargs=threads=4 max_tokens=5`, and the card was put in the board and powered on by Tim Ellis, the one adapter on the port for programs.

| Check | Result |
| --- | --- |
| `llmserial.py ping` | `READY: protocol 1, 4 threads, context 2048` |
| `llmserial.py ask` with no token limit given | Stopped after 5 tokens, reason `max_tokens`: the edited setting is in force |
| `tests/protocol.py --port`, all eight groups | Pass: parity with the recordings, turns, cancel, errors with BUSY three times, resync, fuzz, and the soak, 1,000 requests in 608 s with no framing error |
| `llmserial.py ping` afterwards | `READY` |

So the image with the interrupt runs from a cold boot off the card, and an edited `settings.txt` is read. Not seen: this boot's console, since the adapter was on the other port; so the time from U-Boot's hand-over to the prompt is still not measured. The card was not as `make card` writes it until it was written again (the last entry of this log).

**That card at the console (9 Dec 2026).** Log: `tests/logs/2026-12-09-npu-check.log`, runs k10 to k13 (k10 is noise: the adapter was on the other port). The adapter moved to the console with the board running; `/reboot` typed, and the card booted again with no one typing, twice (k11, and once more when a bench script failed to stop U-Boot).

| | |
| --- | --- |
| U-Boot | `Found U-Boot script /boot.scr`; `settings.txt` 32 bytes, the edited one; the model in 53.4 s; `image.img` 24,140 bytes |
| U-Boot's start to `Starting kernel ...` | 57.3 s by its count |
| `Starting kernel ...` to the banner and `asm-llm>` | 4.47 s, by the host's clock at the serial port. Not measured since D11 until now |
| `/bench`, 3 times | Prompt 96.40 to 96.73 tok/s; the reply cut at 5 tokens, as the edited `settings.txt` asks; 4 of 4 cores |

**The port as a text console at 500,000 baud (9 Dec 2026).** Logs: `tests/logs/2026-12-09-npu-check.log`, run k13 (the console), and `tests/logs/2026-12-09-llm-port-irq.log`, run p8 (the port). The card's image, still in RAM after `/reboot` (CRC-32 `116cf518` checked at U-Boot's prompt), started by hand with `threads=4 max_tokens=5 llm_port=text llm_baud=500000`. At the console: the banner, and `/bench` as before (96.52 tok/s). Then the adapter moved to pins 16 and 18 and opened at 500,000 baud: an empty line brought the prompt, and `/help`, `/bench` twice and a question were echoed and answered there (96.68 and 96.76 tok/s; "Two plus two is four"). 500,000 is the 24 MHz clock divided by 48, a divisor of 3. So `llm_port=text` and a `llm_baud=` other than the default work on the board. In this mode the port is polled, like the console; the framed protocol with its interrupt has run at 115200 only. With one adapter, the two ports were again not used at the same moment.

**The card as built, with the interrupt-fed image (9 Dec 2026).** Logs: `tests/logs/2026-12-09-npu-check.log`, run k16, and the `card:` lines of `tests/logs/2026-12-09-llm-port-irq.log`. `build/card/llm-radxa3w.img` (SHA-256 `0dd5dfb8...5504`, built at `d1895a6`; the image and `sdcard/` have not changed since) written to the test card again, so that the shipping `settings.txt` is back. Mounting the card afterwards to compare its files changed some of the file system's bookkeeping (the card then read back as `2e697d6c...046f`), so it was written a third time, read back equal to the built file, and not mounted again. Then power-on with no one typing, the adapter on the console:

| | |
| --- | --- |
| Memory | Trained to 1332 MHz |
| U-Boot | `Found U-Boot script /boot.scr`; `settings.txt` 19 bytes; the model in 53.4 s; `image.img` 24,140 bytes |
| U-Boot's start to `Starting kernel ...` | 57.4 s by its count |
| `Starting kernel ...` to the banner and `asm-llm>` | 4.45 s by the host's clock |
| `/bench`, 5 times | The recorded 47-token reply each time; prompt 96.47 to 96.78 tok/s, decode 13.18 to 13.21; 4 of 4 cores |

This is the state the card is left in: byte for byte what `make card` builds from the tree.

*Two false starts before it* (runs k14 and k15, and p9 in the other log, whose heading is wrong and is corrected below it). The board had been powered without the card in it, so nothing ran and neither port answered. Claude took 310 bytes of noise on the console's line for the other port's start-up frame and sent frames at 115200 baud into the console's receive pin; Tim Ellis, looking at the wires, said they were on the console, and they were. Total silence on both ports, without even an echo, means no boot loader is running; the card is the first thing to look at.

**Decisions of the afternoon (9 Dec 2026).** Tim Ellis: no 24-hour soak, a one-hour one later; a root `README.md`, which now points to this guide; and the issue upstream is on hold ("im not sure we can upstream if we have changed the rules"). His second serial adapter was not found, so the two ports in use at the same moment stays not verified. Noted while writing the README: the repository has no licence file of its own; `NOTICE` carries the MIT licence of the two projects it is built on, and `sdcard/README.txt` calls the image MIT.

**Licence (9 Dec 2026).** Tim Ellis: "MIT license copyright Timothy Ellis, Fyrby Additive Manufacturing & Engineering. ensure that upstream author is given proper attribution." `LICENSE` is the MIT licence with two copyright notices, his and upstream's as it stands in alesha-pro/llm.asm and in jpr5/llm.asm, both of which carry the one notice, Alexey Fateev's. `NOTICE`, `README.md`, this guide's opening and `sdcard/README.txt` name Alexey Fateev as the author of the project this is a port of and Jordan Ritter as the author of its A64 translation. The MIT licence asks for its notice in every copy, so `make card` now puts `LICENSE` on the card as `LICENSE.txt` (`tools/mkcard.py --licence`).

The card image is therefore a new one: SHA-256 `742be257...d706`, built twice to the same bytes, `sgdisk -v` and `fsck.vfat -n` clean, and its seven files compared equal to their sources through the kernel's FAT driver on a read-only loop device. `image.img` in it is unchanged, CRC-32 `116cf518`. The test card still holds the card image of the entry before last (`0dd5dfb8...5504`): the same program, the older `README.txt` and no `LICENSE.txt`. It has not been written again.

**The framed protocol at 500,000 baud (9 Dec 2026).** Asked for by Tim Ellis. Logs: `tests/logs/2026-12-09-npu-check.log`, run k17 (the console), and `tests/logs/2026-12-09-llm-port-irq.log`, runs p10 and p11 (the port). The card's image, in RAM after `/reboot` (CRC-32 `116cf518` checked), started by hand with `threads=4 max_tokens=5 llm_baud=500000`; `/bench` at the console as before; then the adapter moved to pins 16 and 18.

| Check, `--baud 500000` | Result |
| --- | --- |
| `llmserial.py ping`, before and after | `READY: protocol 1, 4 threads, context 2048` |
| `tests/protocol.py --port`, all eight groups | Pass: parity with the recordings, turns, cancel, errors with BUSY three times, resync, fuzz, and the soak, 1,000 requests in 602 s with no framing error |

At this rate bytes come 4.3 times as fast as at 115200, and the interrupt and its ring kept up through every group. The soak is six seconds shorter than at 115200: nearly all of a request's time is the model's. By the arithmetic of the entry on the ring, a host that broke the receive rule at this rate could outrun the ring during a long prompt; nothing in the suite does that on the board.

**Users build the card themselves (9 Dec 2026).** Tim Ellis, shown what a published card image would redistribute (Rockchip's two boot binaries, Radxa's U-Boot and device tree under GPL-2.0, the model under Apache-2.0): "letting the users build the card themselves sounds great. however we should assume users are dumb and write instructions so dumb people can follow them." So no card image is published, and three things were added to make the build a matter of pasting commands:

- `make model`: the checkpoint's three files from Hugging Face at revision `c1899de`, upstream's exporter from a clone at `31ec3af`, and a check of the result's SHA-256. The exporter was run again here on the checkpoint of 30 Nov: the same 643,469,504 bytes, in 3 s.
- `make parts` (`tools/cardparts.py`): Radxa's image `radxa-zero3_bookworm_kde_b1` from Radxa's releases, checked by SHA-512; the loader area; the 1332 MHz DDR block, made by changing the 78 bytes that Rockchip's `ddrbin_tool.py` changed on 7 Dec; the device tree, read out of the image's root file system with `debugfs`, no root needed. All three came out identical to the pieces used since 8 Dec.
- `CROSS=`, a prefix for the binutils, so that the image can be built on a PC that is not arm64.

`docs/CARD.md` is the step-by-step, from installing the tools to the first question at `asm-llm>`, with what to check when nothing appears (the card missing from the board is first on its list, from today).

*Tried in a clean copy of the tree, with nothing built or fetched:* `make CROSS=aarch64-linux-gnu- BOARD=radxa3w` gave the image, CRC-32 `116cf518`; `make card` before the others said which to run first; `make model` cloned upstream, fetched the two small files and exported (the 1.5 GB weights file was put there by hand, not downloaded again; its address answers with the right size and SHA-256); `make parts` finished a download that lacked its last megabyte and passed its checks; `make card` then gave SHA-256 `742be257...d706`, the card image of the entry before. Not tried: any of it on an x86-64 PC, a full download of either large file through these commands, the two card-writing programs `CARD.md` names beside `dd`, and the instructions in the hands of someone new to all this.
