# llm.asm bare-metal on the Radxa ZERO 3W: plan for Claude Code

Nov 30, 2026 · @Tim Ellis · reworked for the Radxa ZERO 3W on Dec 6, 2026

## This fork

This repository is a fork of `llm.asm-pi`, taken at commit `b9144ed` after milestone 4, and reworked for one board only: the Radxa ZERO 3W (Rockchip RK3566, 4 x Cortex-A55). The Raspberry Pi 5 is no longer a target here. Milestones 0 to 4 were done before the fork and carry over; they have been re-run with the Cortex-A55 as the emulated CPU. The rework changed what the plan says about the hardware, and it raised four decisions that are a person's to make. R1 and R4 were decided on 6 Dec 2026; R2 and R3 are open, and the text below states the proposed answer.

| | Decision | Proposed or decided | Why it needs a person |
| --- | --- | --- | --- |
| R1 | Who loads the image and the model | **Decided:** U-Boot, from an `extlinux.conf` on the card: our image as the kernel, the model as the initrd. Since 8 Dec 2026 from a U-Boot script, `boot.scr`, with the same three files: the U-Boot on the board cuts the initrd size an `extlinux.conf` entry passes (docs/CARD-INTERNALS.md) | Rule 1 as written for the Pi allowed nothing third-party on the card. The RK3566 cannot start without third-party code there: its boot ROM loads a DDR-training blob, U-Boot SPL and TF-A from the card or eMMC. The proposal accepts that chain as this board's firmware. |
| R2 | Which header UART is the LLM port | UART4: pin 18 TX, pin 16 RX, pin 14 or 20 ground | Pins 8 and 10 are the debug console on this board, so the LLM port moves. |
| R3 | HDMI console (M7) | Dropped from the milestones; a stretch goal | There is no firmware service that hands over a framebuffer. A screen needs our own display-controller and HDMI transmitter drivers, likely several thousand bytes and weeks at the bench. |
| R4 | Which memory size the board has | **Decided:** the board is the 8 GB one, with no eMMC; it boots from the SD card | The 1 GB board cannot hold the model and the KV cache. |

## Goal and scope

Build a pure-assembly, no-OS image that boots a Radxa ZERO 3W straight into Qwen3-0.6B chat, with two ways in: the upstream-style console, and a dedicated serial port that carries a machine protocol to the model. Development runs with Claude Code on a DGX Spark-class machine: an ARM64 Linux host, the same architecture as the board. QEMU is the first target, the board the second.

Assumptions to correct before starting:

- **Normal interface** means what upstream `02-baremetal-os` offers: an interactive `asm-llm>` prompt. On this board that is a REPL on the debug UART. A screen is a stretch goal (R3), and so is a USB keyboard.
- **Serial port interface to the LLM** means a second UART on the 40-pin header for programs: framed requests, streamed tokens, cancel, timing stats. It can also run as a plain-text REPL.
- **Model**: Qwen3-0.6B Q8\_0, `.asmbin` v2, 614 MiB. Weights plus KV cache need about 1.1 GiB, so a 2 GB board should fit and 4 GB is comfortable (R4).
- **Out of scope**: networking, Wi-Fi, Bluetooth, SD and eMMC writes, other boards.

Done means:

1. Cold boot reaches the prompt on the debug UART with 4 of 4 cores online.
2. Greedy output is byte-identical to the Linux ARM64 engine (exact build) on upstream's five parity prompts.
3. The host client completes a streamed request and a cancel over the LLM port, and a 1,000-request soak shows no framing error.
4. Decode speed in tok/s is measured and recorded. No target is promised in advance.

## Design philosophy

The image is written in the spirit of upstream `02-baremetal-os`: as small and clean as it can be. Code may be ported in from elsewhere, but it is rewritten to these rules; the habits of the place it came from do not come with it.

1. **Pure assembly.** A64 only, no C, no libc, no runtime dependencies. Nothing third-party is linked in. Beyond the board's boot firmware (R1), the SD card holds only our image, the model and one text file.
2. **Size is a tracked number.** The image is as small as it can be while giving the best performance without losing quality. There is no fixed limit. Every milestone reports the size, and a change that adds bytes says what they buy. (Reworded by Tim Ellis on 9 Dec 2026: "as minimal as possible to enable optimum performance without losing quality". Until then the rule named a budget of 40 KB stripped, against upstream's 27 KB on x86, and `docs/DESIGN.md` a line per file; those figures are estimates now, not limits, and nothing is reported as over them.)
3. **One of everything.** One board, with QEMU `virt` as a test double chosen at assemble time. One model format (`.asmbin` v2, Qwen3 Q8\_0). One matmul kernel in the shipped image. No run-time feature selection, no config file, no option without a user. (Two exceptions were decided on 8 Dec 2026: the output layer's coarse first pass for a greedy pick, `docs/DESIGN.md` D10; and row-scaled weights for the layers, with a kernel of their own and the board's NPU taking a share of each matmul, D11.)
4. **Direct calls.** The REPL calls the tokenizer and transformer as plain functions. No syscall emulation, no interface structs, no layer whose only job is to adapt another layer.
5. **Upstream's machine model.** Identity map with large blocks, interrupts masked, everything polled, a bump arena, a spin-barrier thread pool. One exception since 9 Dec 2026: the LLM port's received bytes come by an interrupt (design decision D13, the hardening M8 names).
6. **One file per concern**, mirroring upstream: boot, drivers, fbcon, runtime, smp, kernel.
7. **Ported means rewritten.** A routine taken from another project is re-expressed in our register conventions, naming and layout, stripped of every path we do not use, and credited in the file header and `NOTICE`. If it cannot be made to fit, write it fresh.
8. **Hard numerical verification.** The exact build matches a reference engine byte for byte. Verification code lives in `tests/`, never in the image. (Since D11, 8 Dec 2026, the shipped image's replies are not the reference engine's: the verification build's are, and the shipped kernels are verified one by one. `docs/DESIGN.md`, section 12.)

## Where the code comes from

The project is a repository of its own, not a fork of upstream. The platform is written fresh with upstream as the model, and the engine is ported routine by routine under rule 7.

| Part | Reference | How it enters our tree |
| --- | --- | --- |
| Platform: boot, drivers, SMP, runtime, REPL, framebuffer console | [Upstream `02-baremetal-os`](https://github.com/alesha-pro/llm.asm/tree/main/02-baremetal-os), file for file | Written fresh in A64. Structure and behaviour follow upstream; the hardware underneath is the board's. |
| Engine: math, matmul, tokenizer, transformer | Upstream `shared/*.asm` is the specification. [jpr5/llm.asm](https://github.com/jpr5/llm.asm) `aarch64/*.s` is a proven A64 translation of it. | Ported one routine at a time into our conventions, each checked against test vectors before the next. |
| Board hardware knowledge | Radxa's documentation, the Linux device tree and drivers, U-Boot's board configuration, Rockchip's register descriptions | Facts only. No code is copied. |
| Reference engine (oracle) | jpr5's Linux binary, exact build, run natively on the Spark | Test-time only. It produces the reference bytes and kernel test vectors; none of it ships. |

What the engine port keeps: the `.asmbin` v2 loader for Qwen3 Q8\_0, the exact matmul kernel (verification build only), and one dotprod (`sdot`) kernel for the shipped image.

What it leaves behind from the jpr5 engine: run-time kernel selection, the interleaved weight copies, the i8mm kernel, NUMA handling, Q4 weights, Qwen3.5 and `.asmbin` v3, worker mode, and the Linux syscalls and CLI.

Not used at all: jpr5's bare-metal platform. It targets UEFI cloud machines and runs the engine as a Linux program behind a syscall shim, with ACPI parsing and a network stack. That is a different design from ours (rule 4).

Both references are MIT-licensed. The board's Cortex-A55 supports dotprod, which the fast kernel needs; `boot.s` checks for it once and halts with a message if it is missing.

## Radxa ZERO 3W facts

These are the facts the design depends on. Each was read on 6 Dec 2026 from the source named, not from memory. Treat each as a claim to confirm on hardware in milestone 5; where the device tree that U-Boot passes disagrees, the device tree wins.

| Topic | Value | Source or status |
| --- | --- | --- |
| SoC and CPU | Rockchip RK3566, 4 x Cortex-A55; cores are `cpu@0`, `@100`, `@200`, `@300` | Linux `rk356x-base.dtsi` |
| Boot chain | Boot ROM, then DDR training and U-Boot SPL, TF-A at EL3, U-Boot proper. Mainline U-Boot has the board as `radxa-zero-3-rk3566_defconfig` | U-Boot v2025.01 |
| Boot files | U-Boot reads `extlinux/extlinux.conf` from the card and runs `booti` with a kernel, an initrd and a device tree | U-Boot standard boot. On the board's U-Boot, 8 Dec 2026: it reads the file and loads all three, then passes the model's size cut short; `boot.scr` is used |
| Load addresses | Kernel at `0x0028_0000`, device tree at `0x0830_0000`, initrd at `0x0A20_0000` | Read from the board's U-Boot on 7 Dec 2026 (Radxa's vendor build; mainline's differ) |
| Image placement | `booti` leaves the image where it was loaded only if bit 3 of the header's flags is set; otherwise it moves it to the base of RAM, address 0, which belongs to the firmware. Our header sets the bit | U-Boot `arch/arm/lib/image.c` |
| Entry state | EL2, MMU and caches off, device tree pointer in x0 | Standard arm64 boot protocol; verify |
| Secondary cores | PSCI over SMC, served by TF-A | `rk356x-base.dtsi`: `method = "smc"` |
| RAM | Starts at address 0. U-Boot treats at most `0xF000_0000` below 4 GiB as RAM; larger boards continue at 4 GiB | U-Boot `rk3568_common.h`; the ranges come from the device tree |
| Peripherals | Between `0xFC00_0000` and 4 GiB: inside the fourth GiB, which also holds RAM on 4 GB and 8 GB boards | `rk356x-base.dtsi`. The image maps that GiB as devices and does not use its RAM |
| Console UART | UART2 at `0xFE66_0000`, header pin 8 TX and pin 10 RX, 1,500,000 baud 8N1, 24 MHz clock. A 16550 (Synopsys DesignWare), registers 4 bytes apart; not a PL011 | U-Boot defconfig; Radxa hardware-interface page |
| Header UART for the LLM port | UART4 at `0xFE68_0000`: pin 18 is GPIO3\_B2, UART4 TX; pin 16 is GPIO3\_B1, UART4 RX; both pin function 4 | Radxa hardware-interface page; Linux `rk3568-pinctrl.dtsi` |
| Bringing UART4 up | U-Boot does not set it up. The image must select the pins' function and ungate the UART's clock itself. Collected and in `drivers.s` since 8 Dec 2026: U-Boot leaves the clock running from the crystal and the pins as inputs | To work out in M5 from Linux's pinctrl and clock drivers |
| Timer | Generic timer; U-Boot is built for a 24 MHz counter | U-Boot defconfig; read `CNTFRQ_EL0` |
| Screen | No firmware framebuffer service. Display is the VOP2 controller at `0xFE04_0000` and a DesignWare HDMI transmitter at `0xFE0A_0000` | `rk356x-base.dtsi`; see R3 |
| SD card | DesignWare MMC controller at `0xFE2B_0000`. Not driven by the image: U-Boot loads everything | `rk356x-base.dtsi` |
| Emulation | QEMU has no RK3566 machine and its `virt` machine has no 16550 | Use QEMU `virt` with `-cpu cortex-a55` as the test double; the 16550 code runs first on the bench |

Starting `extlinux/extlinux.conf` (as planned; the card has `sdcard/boot.cmd` and `settings.txt` since 8 Dec 2026):

```
default llm
label llm
    linux /image.img
    initrd /qwen3-0.6b-q8_0.asmbin
    fdt /rk3566-radxa-zero-3w.dtb
    append max_tokens=128
```

The `append` line is the image's bootargs. The device tree file is the one that belongs to the U-Boot on the board; the image reads only RAM, reservations, cores, the PSCI method, bootargs and the initrd range from it.

## Architecture

The image is one flat binary with an arm64 Linux Image header, which U-Boot's `booti` and QEMU `-kernel` both load and enter with the device tree pointer in x0. All addressing is PC-relative, so the image runs wherever it is loaded and carries no relocation code.

The repository mirrors upstream's Phase 02 directory, one file per concern:

```
boot.s        Image header, EL2 entry, BSS, page tables, vectors, CPU feature check
fdt.s         minimal device-tree reader: RAM, reservations, bootargs, initrd range
drivers.s     UART (two ports: 16550 on the board, PL011 in QEMU), generic timer, PSCI reset and power-off
runtime.s     model binding, arena, bootargs options
smp.s         PSCI core start, spin-barrier parallel-for
kernel.s      banner, asm-llm> REPL, slash commands, chat loop
serial.s      LLM port: framing and request loop
board.inc     assemble-time constants for BOARD=radxa3w or BOARD=virt
engine/       math.s  matmul.s  tokenizer.s  transformer.s  constants.inc
link.ld
sdcard/       boot.cmd (U-Boot's script), settings.txt, README.txt
tests/        Linux test driver for the engine, kernel vectors, QEMU and hardware tests
tools/        llmserial.py, console.py, mkcard.py, cardparts.py
docs/         DESIGN.md, RADXA3W.md, CARD.md (making the card, step by step),
              CARD-INTERNALS.md (how the card is built)
README.md     the front page; points to docs/RADXA3W.md
```

`board.inc` holds what differs between the two targets as constants: UART bases and kind, and which entries of the translation table are devices. The device tree supplies the rest: RAM ranges, reservations, cores, the PSCI method, bootargs and the initrd range.

The engine files assemble two ways, as upstream's `shared/` does: into the image, and into a Linux test program used only by `tests/`. The test driver's syscalls live in `tests/`, never in `engine/`.

Boot and run sequence:

1. `boot.s` sets up EL2, clears BSS, checks CPU features, builds the identity map and installs vectors.
2. `fdt.s` reads RAM ranges, reservations, bootargs and the initrd range.
3. `smp.s` starts cores 1 to 3 through PSCI.
4. `runtime.s` binds the model in place (the initrd, on QEMU and on the board alike) and carves the KV-cache arena.
5. `kernel.s` prints the banner, then polls both UARTs. A console line or an LLM-port frame becomes one generation, with tokens written back to the side that asked.

The engine serves one request at a time and holds one KV cache. Each interface owns the conversation while it is talking; a request from the other side resets the KV cache first and the console prints one line saying so. A request that arrives while the engine is busy gets a BUSY error.

## Serial LLM interface

The board has two serial ports with different jobs, both on the 40-pin header: the debug UART is the human console, and UART4 is the program-facing LLM port (R2).

| Port | Connector | Adapter on the Spark | Role | Default |
| --- | --- | --- | --- | --- |
| Console | Header pins 8 (TX), 10 (RX), 6 (GND) | 3.3 V USB-TTL adapter that can do 1,500,000 baud | U-Boot's log, boot log and `asm-llm>` REPL | 1500000 8N1, as U-Boot leaves it |
| LLM port | Header pins 18 (TX), 16 (RX), 20 (GND) | 3.3 V USB-TTL adapter | Framed protocol, or a second text REPL | 115200 8N1 |

Bootargs on the `append` line select the mode: `llm_port=frames` (default), `text` or `off`, and `llm_baud=N` for higher rates once tested.

**Messages.** In `frames` mode the port speaks a protocol of our own, kept to seven message types. Host to board: GENERATE (flags for reset and think, max tokens, temperature, top-p, seed, then the user text in UTF-8), CANCEL and PING. Board to host: READY (protocol version, context length, threads), TOKEN (raw bytes of one token), DONE (stop reason, prompt and generated token counts, prefill and decode nanoseconds, context position) and ERROR (one code byte). The board applies the chat template; the host sends plain text. The exact byte layout is fixed in `docs/DESIGN.md` before any code.

**Framing.** A UART can drop or corrupt bytes, so the link must resynchronise by itself. Each message is one type byte, the body and a CRC-32, COBS-encoded and ended by a zero byte. A frame with a bad CRC is dropped and answered with ERROR; the receiver picks up again at the next zero byte. PING makes the board resend READY, so a host can attach at any time.

**Receive rule.** The platform runs with interrupts masked and polls everything. While the model computes, the port is polled about once per token, and the UART's receive FIFO holds few bytes (its depth on the RK3566 is to be read in M5). The host therefore sends nothing but CANCEL while a request is in flight; GENERATE frames are accepted only when idle, when the loop polls tightly. Milestone 8 hardens this with RTS/CTS or an interrupt-fed receive ring.

**Host tool.** `tools/llmserial.py` (Python, pyserial) is the only host software: `chat`, `ask`, `bench` and `ping` against a serial device such as `/dev/ttyUSB0`, and the library the tests import.

**In QEMU.** `virt` has one UART in QEMU 8.2.2, so the LLM port is tested on an image assembled with the console and LLM port swapped onto it (`BOARD=virt-llm`). Tests attach through a Unix socket.

## Milestones

Ten milestones, each ending in an acceptance check, a size report, and a stop for review. Milestones 0 to 4 need only the Spark and are done; 5 onward need the board and a person at the bench.

### M0. Workstation, repository and oracle

- Confirm the host: `uname -m` reports `aarch64` on DGX OS or another Ubuntu-based Linux. Install with apt: `binutils`, `make`, `clang`, `lld`, `qemu-system-arm`, `qemu-user`, `python3-serial`, `python3-numpy`, `git`. The native tools target the board's architecture, so there is no cross toolchain and no container.
- Check that `/dev/kvm` exists and the user may open it. With KVM, QEMU runs the full model at near-native speed; without it, QEMU tests use TCG and the full-model QEMU run is dropped.
- Create the new repository. Clone upstream and jpr5 beside it as read-only references; neither is a submodule or a build input.
- Build jpr5's Linux engine natively with `A64_EXACT=1`, export Qwen3-0.6B to `.asmbin` v2 with upstream's exporter, and record reference output for upstream's five parity prompts plus input and output vectors for each numerical kernel.
- Assemble a ten-line hello image for `BOARD=virt` and see it print in QEMU.

Accept: references and vectors are stored under `tests/expected/`, and the hello image prints in QEMU on the Spark.

### M1. Design document, no code

- Write `docs/DESIGN.md`: the eight rules, register and naming conventions, macro policy, file map, memory map, a size estimate per file.
- Inventory every routine in upstream `shared/`: keep or drop, and which reference its A64 form is ported from.
- Fix the serial protocol's byte layout.

Accept: a person has reviewed the document before any assembly is written.

### M2. Engine port

- Port `math.s`, `matmul.s`, `tokenizer.s`, `transformer.s` routine by routine under rule 7. Each routine passes its kernel vectors before the next is started.
- Build the Linux test driver in `tests/` and run the whole engine natively on the Spark: synthetic models first, then the 614 MiB model.
- Run the same tests under `qemu-aarch64 -cpu cortex-a55`. The Spark's cores implement far more than the board's, so an instruction the board lacks must fault here, not on the bench.

Accept: the exact build is byte-identical to the references on all five prompts at 1 and 4 threads; the sdot build gives the same bytes at every thread count; `engine/` contains no syscall and nothing on the dropped list.

### M3. Bare metal on QEMU virt

- Write `boot.s`, `fdt.s`, `drivers.s`, `runtime.s`, `smp.s`, `kernel.s`. Boot with `-kernel` and `-initrd`.
- REPL as upstream: `/clear`, `/new`, `/reset`, `/think`, `/nothink`, `/bench`, `/help`, `/reboot`, `/halt`; multi-turn chat with a persistent KV cache, the `ctx=X/N` stats line and the automatic reset near the limit.
- Bootargs as upstream: `prompt=`, `max_tokens=`, `ctx=`, `threads=`, `think=`, `raw=`, `single_turn=`, `temp=`, `topp=`, `seed=`, `print_tokens=`, `shutdown=`.
- Run under TCG with `-cpu cortex-a55 -smp 4` at EL1 and EL2. If KVM is available, also run the full model with `-accel kvm -cpu host -smp 4`.

Accept: a scripted session matches the references at 1 and 4 cores, at EL1 and EL2.

### M4. LLM serial port in QEMU

- Write `serial.s` and `tools/llmserial.py`.
- Tests: READY and PING, generation equal to console output, cancel during prefill and decode, every error code, corrupted frames and resynchronisation, a fuzz pass.

Accept: the suite is green and a 1,000-request soak on a synthetic model shows no framing error.

### M5. First light on the board

- Stage the SD card's files with `tools/mksd.sh`. Print on the debug UART: exception level, MIDR, CNTFRQ, RAM ranges and reservations, bootargs, the initrd range.
- Start cores 1 to 3 with PSCI. Echo characters on the console. Select UART4's pins and ungate its clock, then echo on it too.

Accept: 4 of 4 cores online, both UARTs echo, and every row of the facts table is confirmed or corrected in `docs/RADXA3W.md`.

### M6. Model on the board

- Boot with the model as the initrd. Generate first tokens. Run the parity prompts with the exact build, then switch to the sdot build. Run the protocol suite over the real LLM port.

Accept: all five parity prompts are byte-identical to the references in the exact build on real hardware, and the protocol suite is green over the wire.

### M7. (dropped: HDMI console)

Not a milestone on this board; see R3 and the stretch goals.

### M8. Performance and hardening

- Find out what CPU clock U-Boot leaves, print it at boot, and raise it to the maximum the board's default voltage allows if it is lower.
- Tune the one sdot kernel for the Cortex-A55: rows per pass, prefetch distance, 3 against 4 threads. Each experiment is an assemble-time constant; only the winner stays in the source.
- If an interleaved weight layout proves much faster, make it an exporter option that writes the layout to the file. Do not add a run-time copy.
- Harden serial receive with RTS/CTS or an interrupt-fed ring, whichever costs fewer bytes. Run a 24-hour soak with a heatsink.

Decided by Tim Ellis on 9 Dec 2026: the serial receive is done first (M8.1); the 24-hour soak comes after all other work, if at all (M8.2); `npu.s` and `smp.s` standing a little over their size lines is accepted (M8.3); the clock and kernel items above are closed by the work of 7 and 8 Dec, decisions D10 to D12, and are not done again (M8.4). RTS/CTS cannot be had: no UART's flow-control pins are on the board's header (Radxa's pin table, and the device tree's `uart4m1` group, which is two pins).

Later on 9 Dec 2026, Tim Ellis: no 24-hour soak; a one-hour soak will be run later.

Accept: a tok/s table sits in `docs/RADXA3W.md`, and the soak shows zero framing errors and zero hangs.

### M9. Documentation and release

- Write `docs/RADXA3W.md` in upstream's README style: build, wiring, card layout, commands, protocol, size breakdown, verified and not-verified lists.
- Package the card's files without the model, and open an issue upstream asking to be listed under Ecosystem. (Tim Ellis, 9 Dec 2026: not sure this can go upstream now that the rules have been changed. No issue is opened unless he says so. The card as built carries the model, as he asked on 8 Dec 2026.)

Stretch goals, each a separate decision with its cost in bytes stated: an HDMI text console (VOP2 and HDMI transmitter drivers, then `fbcon.s` after upstream's); a USB keyboard; a UART chainloader for development; other Qwen3 sizes.

## Risks and decision gates

On the Pi the largest unknown was how 614 MiB of weights reach RAM. On this board it is settled by R1: U-Boot loads the model as the initrd, the same path as QEMU and as upstream's `-initrd`, and no storage driver is written. What remains to check at the bench is that the U-Boot on the board loads a file of that size and leaves it intact.

### Gate G1: model loading

| Check | Assessment |
| --- | --- |
| U-Boot loads `qwen3-0.6b-q8_0.asmbin` (614 MiB) to `0x1218_0000` and passes its range in the device tree | Expected to work: the load ends near `0x3878_0000`, well inside RAM on a 2 GB board. FAT reads of this size take tens of seconds. The image checks the model's header at boot; M6 adds a one-time check of the whole file against its SHA-256 from the host. |

If it fails, stop and ask: the fallback is our own SD driver, a large cost in bytes.

### Other risks

| Risk | Mitigation |
| --- | --- |
| The 16550 UART code cannot run in QEMU | It is about 30 instructions, assembled for the board only; M5 exercises all of it with captured logs |
| UART4 needs pin and clock set-up that the firmware does not do | Collect the register facts from Linux's drivers before the bench session; M5 confirms them |
| The fourth GiB holds both RAM and peripherals | Map it as devices and keep the arena out of it; costs up to 768 MiB of RAM on 4 GB and 8 GB boards, none on 2 GB |
| A 2 GB board is tight | The image stops with a message if the arena does not fit; measure the real need in M6 |
| One sdot kernel on file-layout weights is slow on the A55 | The A55 is an in-order core and much slower than the Pi's A76. Measure in M8; an exporter-side layout is the allowed fix, a run-time copy is not |
| UART receive overrun while the model computes | The receive rule in the protocol; then RTS/CTS or interrupt-fed receive in M8. Decode on the A55 is slower, so the wait between polls is longer |
| CPU clock after U-Boot's hand-off is unknown | Read and print it at boot; set it in M8 |
| Firmware and TF-A occupy low RAM | Allocate only from device-tree `/memory` minus every reservation, never below the image end |
| The U-Boot on the board is Radxa's vendor build, not mainline | Record the U-Boot version with every hardware result; the facts table is confirmed against the one in use |
| Thermal throttling under a 4-core load, with no fan | Heatsink; nothing throttles without an OS, so watch for instability in the soak |
| QEMU `virt` has no RK3566 peripherals | Board-only code is the 16550 access and UART4's set-up; keep both small and test them on hardware with captured logs |

## Working rules

Claude Code does everything that runs on the Spark and stops wherever hands on hardware are needed. Export this doc as Markdown to `docs/PLAN.md` in the new repository, then start Claude Code with: "Read docs/PLAN.md. Start at M0. Stop at every acceptance check and at anything that needs the bench."

Rules for Claude Code:

- The eight design rules outrank convenience. When a rule and a shortcut conflict, stop and ask; do not bend the rule.
- Target code is A64 assembly in GAS syntax that assembles with both GNU `as` and clang. Never use x18; keep `sp` 16-byte aligned. Host tools are Python 3 with pyserial and numpy.
- Assemble everything with `-march=armv8.2-a+dotprod`. A test that passes only on the Spark's own CPU proves nothing about the board; it counts once it passes under `-cpu cortex-a55`.
- Never copy a file from a reference repository into the tree. Port one routine at a time, rewritten to `docs/DESIGN.md`, with its origin credited in the file header and `NOTICE`.
- Add no option, abstraction or code path without a named user in this plan. Delete experiments once they are decided.
- Report stripped image size, per file, at the end of every milestone.
- Make targets: `make`, `make run` (QEMU), `make test`, `make test-hw PORT=... LLM_PORT=...`, `make size`.
- Read addresses and clocks from the device tree before trusting this plan. Where they differ, fix `board.inc` and correct `docs/RADXA3W.md`.
- Never write to a block device: no `dd`, `mkfs`, `wipefs` or `parted` on `/dev/sd*`, `/dev/mmcblk*` or `/dev/nvme*`. `tools/mksd.sh` only copies files into a mounted volume path passed by the user. Putting U-Boot on the card or the eMMC is a bench task for the person.
- Never report a hardware result without the captured serial log saved under `tests/logs/`.
- Ask first before using `sudo`, adding a host dependency or downloading the model checkpoint.
- One commit per logical change; end each milestone with green tests and a short entry in `docs/RADXA3W.md`.

Bench tasks for the person:

- [ ] Gather a Radxa ZERO 3W with 2 GB or more, a heatsink, a 5 V 2 A USB-C supply, a microSD card, a USB card reader, two 3.3 V USB-TTL adapters (the console's must do 1,500,000 baud) and jumper wires.
- [ ] Put a bootable U-Boot on the card or the eMMC: flashing one of Radxa's system images does this. Confirm that U-Boot's log appears on the console adapter.
- [ ] Make sure the card has a FAT or ext4 partition that U-Boot reads, with about 700 MB free, and mount it on the Spark.
- [ ] Wire the console: adapter RX to pin 8, adapter TX to pin 10, ground to pin 6. Wire the LLM port: adapter RX to pin 18, adapter TX to pin 16, ground to pin 20. Leave the adapters' power pins unconnected.
- [ ] Plug both serial adapters into the Spark and add the user to the `dialout` group.
- [ ] Give Claude Code the two stable device names under `/dev/serial/by-id/` and the path where the card mounts.
- [ ] Swap the card and power-cycle when asked.

## Sources

- [alesha-pro/llm.asm, 02-baremetal-os](https://github.com/alesha-pro/llm.asm/tree/main/02-baremetal-os): the project being ported; read from a clone on 30 Nov 2026.
- [jpr5/llm.asm](https://github.com/jpr5/llm.asm): A64 engine, bare-metal platform, worker protocol; read from a clone on 30 Nov 2026.
- [Radxa ZERO 3 hardware interface](https://docs.radxa.com/en/zero/zero3/hardware-design/hardware-interface): the 40-pin header's functions and the debug serial port; read 6 Dec 2026.
- Linux v6.12 `arch/arm64/boot/dts/rockchip/`: `rk356x-base.dtsi`, `rk3566-radxa-zero-3.dtsi`, `rk3566-radxa-zero-3w.dts`, `rk3568-pinctrl.dtsi`: peripheral addresses, cores, PSCI method, UART pin groups.
- U-Boot v2025.01: `configs/radxa-zero-3-rk3566_defconfig`, `include/configs/rk3568_common.h`, `arch/arm/lib/image.c`: console UART and baud rate, load addresses, how `booti` places an image.
