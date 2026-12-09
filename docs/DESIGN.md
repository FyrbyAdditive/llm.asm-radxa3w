# llm.asm-radxa3w design

Status: **reviewed 30 Nov 2026** as the design of `llm.asm-pi`; **reworked 6 Dec 2026** for the Radxa ZERO 3W; the reworked parts (sections 4, 5, 10, 11, 13 and the board's UART) were read against the source and the board's logs on 9 Dec 2026, by Claude at Tim Ellis's request, and corrected where they had fallen behind. What that reading found is in `docs/RADXA3W.md`, "Design review". The open decisions R1 to R4 are in [PLAN.md](PLAN.md). D1 to D8 were accepted as recommended, with one change from the review: SMP follows upstream properly (D9, section 6): cores are discovered from firmware tables, not assumed.

This document fixes how the image is built before any of it is written: the rules, the conventions every file follows, the memory map, which routines are ported and from where, the serial protocol's bytes, and a size estimate per file. [PLAN.md](PLAN.md) says what is built and in what order; this says how.

References were read from clones at `alesha-pro/llm.asm@31ec3af` ("upstream") and `jpr5/llm.asm@251f38d` ("jpr5").

## 1. Decisions that need a reviewer

These are the places where this design departs from the plan, or where the plan left a choice open. Each has a recommendation; everything else in the document assumes the recommendation is accepted.

| # | Question | Recommendation | Why |
| --- | --- | --- | --- |
| D1 | Which exception level does the image run at? The plan says "`boot.s` sets up EL2". | Enter at EL2 or EL1, and if at EL2, drop to EL1 at once. Everything after the first screen of `boot.s` runs at EL1. | M3 requires both entry levels to work. Running at EL2 needs a second set of system-register names for the same code (`TCR_EL2`, `SCTLR_EL2`, ...). Dropping costs about ten instructions and leaves one code path. Nothing we use needs EL2. |
| D2 | Frame check: the plan says CRC-16. | CRC-32 (IEEE, the zlib polynomial), 4 bytes. | The CPU has a `crc32b` instruction, and Python has `zlib.crc32`. That is one instruction per byte on the board and no code on the host, against a hand-written bit loop or table on both sides for CRC-16. |
| D3 | Which arithmetic does the one shipped `sdot` kernel use? | Start with upstream's float order (jpr5 "variant 1"). Revisit only in M8, with measurements. | With weights in [-127, 127], which is all the exporter writes, this kernel is byte-identical to the exact kernel. The shipped image would then match the references too, not only the verification build. jpr5 measured the reordered variants at up to 20 % faster on an Apple core; whether that holds on the board's Cortex-A55 was an M8 question (the kernel there now is the board's own, `docs/RADXA3W.md`, 7 Dec 2026). |
| D4 | The pre-tokenizer. jpr5 splits text with a hand-coded regex and Unicode tables before BPE (7.7 KB of code and tables). Upstream has none. | Do not port it. | Upstream is the specification and does not have it. All five parity prompts tokenize identically with and without it (checked against the oracle with `--no-pretok`). It would be the largest single item in the image. |
| D5 | Model header validation. Upstream's `model_check` has 18 separate error messages. | One check, one message: magic, version 2, flags, and declared size no larger than the bytes actually loaded. | One model format (rule 3). The check that matters on the board is "did the whole file arrive", which the size test covers. |
| D6 | Upstream commands missing from the plan's list: `/more` (continue a reply cut at `max_tokens`), `/quit`, and Ctrl-R reboot polled once per token. | Leave all three out. | The plan lists the REPL commands explicitly, and rule 3 says no option without a user. Say so if any of them is wanted. |
| D7 | How does the Linux test driver run 4 threads? | The spin-barrier pool in `smp.s` assembles into the test driver unchanged; `tests/` only supplies thread start through `clone`. | The pool that ships is then the pool that was tested for thread-count parity. The PSCI start routine is dead code in the test binary; there is no conditional assembly. |
| D9 | How many cores are there, and how are they started? (Added in review.) | Discover them, as upstream does from the ACPI MADT: read every `/cpus` node and the `/psci` method from the device tree. Up to 64 cores; no core count, `CPU_ON` target or PSCI conduit is assembled in. | Upstream's SMP works on whatever machine it boots on and reports detected and online cores separately. The same image then runs on the board's 4 cores and on QEMU at any `-smp`. |
| D8 | QEMU 8.2.2 (Ubuntu 24.04) gives `virt` one PL011, even with two `-serial` options. | Use the plan's fallback in M4: assemble with the console and the LLM port swapped onto the single UART. | Building a newer QEMU would be a host dependency for one test path. |
| D10 | The output layer is the largest matmul of a decode step, and a greedy pick needs only its largest logit. May the image hold a second, coarse copy of that one matrix and a second inner loop to read it? (Added 8 Dec 2026, after measuring it on the board.) | Yes, for a greedy pick only (`engine/head2.s`). Accepted by Tim Ellis, 8 Dec 2026. | Decode goes from 11.33 to 12.56 tok/s and every reply keeps the oracle's tokens: the rows that could hold the largest logit are recomputed by the one kernel, so rule 8 is untouched. It is an exception to rule 3's "one matmul kernel": the first pass is a loop of its own. It costs 82 MiB of the arena, 1.3 s at boot and 3.5 KB of image. |
| D11 | The layers' matmuls are nearly all of a prompt's time and most of a decode step's. May the image round the layers' weights a second time, to one scale a row, compute them with a kernel of its own, and share each matmul with the RK3566's NPU? (Added 8 Dec 2026, after measuring six paths on the board: `docs/RADXA3W.md`, "Decided: the NPU and row-scaled weights".) | Yes: path 6 of that entry. Decided by Tim Ellis, 8 Dec 2026. | The prompt goes from 21.7 to 96.7 tok/s and decode from 12.56 to 13.2. It ends rule 8's byte-for-byte match of whole replies with the reference engine: replies are this arithmetic's own. It is an exception to rule 3 (a second kernel for the layers, `engine/rowq.s`, and a device with no test double, `npu.s`), and to rules 1 and 7 in one place: the NPU's task is a list of 113 register values traced from Rockchip's closed library, data that cannot be rewritten, only credited. What replaces the lost check is in section 12. It costs 840 MiB of memory for two more copies of the layers' weights, and their conversion at start-up. |
| D12 | Which clocks does the image set on the board, and what does the card set before it? (Added 9 Dec 2026; the settings date from 7 and 8 Dec.) | The fast settings: the cores at 1416 MHz, the cluster's clock undivided, the memory port's clock undivided, and on the card a memory set-up changed to 1332 MHz. Decided by Tim Ellis, 8 Dec 2026 ("fast obviously"), over the settings Rockchip gives every RK3566 (tag `card-stock`). | 96.7 and 13.2 tok/s against 79.7 and 10.28. The cluster's clock at the cores' rate and the memory at 1332 MHz are outside Rockchip's settings and rest on one board's soaks; a board where they do not hold fails to boot or computes wrongly, and nothing in the image can tell. Section 10 says what is set where. |
| D13 | The engine runs for up to 12 ms between two places where the LLM port could be polled, and the UART holds 64 bytes, 5.5 ms of a host sending at 115200 baud. How does the port lose no byte while the model computes? (Added 9 Dec 2026; milestone M8.) | One interrupt, on the boot core: each byte the LLM port's UART receives is moved to a 4 KiB ring in memory, which the port's polls empty. Everything else stays polled and masked. Decided by Tim Ellis on 9 Dec 2026 ("choose more reliable route"), over two ways that keep everything polled: leaving the receive rule a duty of the host, or answering BUSY when the UART reports bytes lost. The polled receive is tag `rx-polled`. | The plan offered RTS/CTS or an interrupt-fed ring, whichever is fewer bytes. RTS/CTS is not to be had: the header carries no flow-control pin of any UART. Polling more often is not enough without cutting the engine's longest jobs apart, in the engine, for the port's sake: the output layer's first pass is one job of 12 ms on the board (measured), and a sampled token's whole output layer is one job too. The interrupt is 248 bytes, the exception to rule 5, and a way to fail that a polled image does not have: an interrupt nobody ends hangs the board. |

## 2. Rules

The eight design rules, restated from the plan. They outrank convenience; when one conflicts with a shortcut, work stops and a person decides.

1. **Pure assembly.** A64 only. Nothing third-party is linked in. One exception (D11): the register values of the NPU's matmul task, traced from Rockchip's library, are a table in the image.
2. **Size is a tracked number.** As small as it can be while giving the best performance without losing quality; no fixed limit (Tim Ellis, 9 Dec 2026, in place of a budget of 40 KB). Every milestone reports it per file, and a change that adds bytes says what they buy.
3. **One of everything.** One board (plus QEMU `virt` as a test double chosen at assemble time), one model format, one matmul kernel in the shipped image, no run-time feature selection. Two exceptions, each decided by a person. D10: the output layer's coarse first pass for a greedy pick; every logit that can matter still comes from the one kernel. D11: the layers' matmuls have a kernel of their own for row-scaled weights, and on the board the NPU computes a share of their rows.
4. **Direct calls.** No syscall emulation, no interface structs, no adapter layers.
5. **Upstream's machine model.** Identity map with large blocks, interrupts masked, everything polled, a bump arena, a spin-barrier thread pool. One interrupt is the exception (D13).
6. **One file per concern**, mirroring upstream.
7. **Ported means rewritten**, credited in the file header and `NOTICE`.
8. **Hard numerical verification.** Verification code lives in `tests/`, never in the image. Since D11 the shipped arithmetic is not the reference engine's: the verification build of the engine matches the reference byte for byte, and the shipped kernels are each verified against a statement of their own arithmetic (section 12).

## 3. Conventions

### Toolchain

- GAS syntax, plain `.s` files, no C preprocessor. Every file assembles with GNU `as` and with clang's integrated assembler, and both must produce the same bytes (checked by `make test`).
- Every file starts with `.arch armv8.2-a+dotprod` (`serial.s` adds `+crc` for its `crc32b`). The Makefile passes `-march=armv8.2-a+dotprod` as well.
- Allowed beyond base ARMv8.0: NEON `sdot` (dotprod), the `crc32b` instruction, and LSE atomics. All three are present on the Cortex-A55. Not allowed: SVE, i8mm, half-precision arithmetic (`fcvtl` half-to-single is base NEON and is allowed).

### Registers

Calls between files follow AAPCS64 exactly:

| Registers | Use |
| --- | --- |
| x0-x7, v0-v7 | Arguments and results |
| x8-x17, v16-v31 | Scratch; a callee may destroy them |
| x18 | **Never used**, read or written |
| x19-x28, the low halves of v8-v15 | Callee-saved |
| x29, x30 | Frame pointer and link register; saved as a pair by any routine that calls another |
| sp | 16-byte aligned at all times; registers are pushed in pairs |

A routine that is called only from inside its own file may use a private contract (for example "preserves everything except x0 and v0-v3"). Such a routine is not `.global`, and its header comment states the contract. The kernel test driver reaches these routines by making their symbols global in a copy of the object (`objcopy --globalize-symbol`); the source stays private.

There is no per-core register. A core learns its number from the argument PSCI passes it and keeps it on its own stack.

### Addressing

The image is linked at address 0 and runs wherever it is loaded, so absolute addresses are forbidden:

- Symbols are reached with `adr`, or `adrp` + `add` through the `adrl` macro.
- No `ldr xN, =symbol` and no `.quad symbol`. Constant pools may hold numbers, never addresses.
- Jump and string tables store offsets relative to the table.

`make test` fails if the linked image contains any relocation.

### Naming

- Routines are `lower_snake_case`, prefixed by their file's concern: `con_putc`, `llm_getc`, `fdt_scan`, `smp_init`, `tok_encode`, `npu_init`.
- Names inherited from upstream lose their x86 suffixes: `rmsnorm_avx2` becomes `rmsnorm`, `fast_expf_avx2` becomes `expf8` (it handles eight lanes at a time).
- Globals are `g_name`. Assemble-time constants are `UPPER_CASE`; struct offsets carry their struct's prefix (`HDR_DIM`, `CTX_BUF_X`), as upstream.
- Local labels are numeric (`1:`, `2b`) for short jumps and `.Lname` for anything further than a screen.

### File headers

Every `.s` file opens with a comment block naming: what the file does, the routines it exports with C-style prototypes and register contracts, and where each ported routine came from (project, file, commit). `NOTICE` at the repository root repeats the credits with both MIT licence texts.

### Macros

Macros are kept few. Those shared between files live in `macros.inc`:

| Macro | Expands to |
| --- | --- |
| `fn name` | `.global` and the label of an exported routine |
| `adrl reg, sym` | `adrp` + `add :lo12:`, for symbols in `.bss`; `.text` and `.rodata` are within reach of a plain `adr` or a literal `ldr` |
| `push2 a, b` / `pop2 a, b` | `stp a, b, [sp, #-16]!` / `ldp a, b, [sp], #16` |

A file may define a macro of its own for a kernel body that is repeated with different registers (the 32-byte block of `matmul.s` is one). Its comment names every register it touches that is not an argument. Not allowed anywhere: a macro that hides a branch or a call. Plain repetition uses `.rept` or `.irp`.

### Sections

`.text.boot` (the Image header and entry, first in the image), `.text`, `.text.init` (core bring-up in `smp.s`: the Linux test driver links with `--gc-sections`, which drops it and with it the pool's only references to the platform), `.rodata`, `.bss`. There is no `.data`: nothing in the image is initialised and writable, so the flat binary ends where `.rodata` ends and `.bss` costs no bytes on the card.

## 4. File map

| File | Contents | Reference |
| --- | --- | --- |
| `boot.s` | Image header, entry at EL2 or EL1, drop to EL1, BSS clear, CPU feature check, page table, MMU and caches, exception vectors, call into `kernel_main` | Upstream `boot.asm`, written fresh |
| `fdt.s` | Device-tree reader: `/memory`, `/reserved-memory` and the memory reservation block, `/chosen` bootargs and initrd range, `/cpus` core list, `/psci` method | None upstream (Multiboot); written fresh |
| `drivers.s` | UART access for two ports (16550 on the board, PL011 on `virt`), generic timer, PSCI reset and power-off, `con_*` console output and line input; on the board, the cores' clock and bus dividers (`board_init`) and UART4's pins and clock (`llm_init`) | Upstream `drivers.asm`, written fresh |
| `runtime.s` | Arena, model binding, bootargs parsing, number parsing and printing | Upstream `runtime.asm` |
| `smp.s` | Core discovery and PSCI start, spin-barrier pool, `par_matmul`, `par_rowq`, `par_attn`, `par_silu`, `par_head2`, `smp_stop` | Upstream `smp.asm` |
| `kernel.s` | Banner, REPL, slash commands, chat loop, generation loop shared by both ports | Upstream `kernel.asm` |
| `serial.s` | LLM port: COBS, CRC, frame receive and send, request handling | Ours; no reference |
| `npu.s` | Board only: the RK3566's NPU. Power and reset, the layers' weights a third time in its layout, the share of each row-scaled matmul it takes, start, wait and give-up, its sums into results (D11) | Ours; register places from Linux's Rocket driver, the task's shape entries measured on the board |
| `npu-list.inc` | The register list of one NPU matmul task: 113 values and the tail | Data traced from Rockchip's librknnrt 2.3.0 (D11); credited, not rewritten |
| `board.inc` | Assemble-time constants for `BOARD=radxa3w` or `BOARD=virt` | Ours |
| `macros.inc` | The macros above | Ours |
| `engine/constants.inc` | `.asmbin` header, tokenizer and context struct offsets | Upstream `shared/constants.inc` |
| `engine/math.s`, `matmul.s`, `tokenizer.s`, `transformer.s` | The inference engine | Upstream `shared/*.asm` as specification; jpr5 `aarch64/*.s` as the A64 form |
| `engine/head2.s` | The output layer in two stages for a greedy pick: the coarse copy, its first pass, the list of rows to redo (D10) | Ours; no reference |
| `engine/rowq.s` | The layers' matmuls: the row-scaled copy of a matrix, 15-bit activations as two int8 digits, the kernel, the NPU's sums into results (D11) | Ours; no reference |
| `tools/mkcard.py`, `sdcard/` | The SD card as an image file: partition table, the board's boot loader copied from Radxa's image, and a FAT partition with U-Boot's script (`sdcard/boot.cmd`, wrapped as `boot.scr`), `settings.txt`, the image, the model, the device tree, a README and the licence (docs/CARD-INTERNALS.md). Host-side; writes a file, never a device | Ours |
| `tools/cardparts.py` | `make parts`: the board's boot loader and device tree out of Radxa's system image, which it downloads and checks; the DDR block for 1332 MHz. Host-side; writes files | Ours; the 78 changed bytes are what Rockchip's `ddrbin_tool.py` writes |
| `tests/` | Linux test driver, kernel vector runner, QEMU and hardware tests | Ours |

### What the engine needs from outside

Rule 4 forbids a syscall-shaped shim. Upstream's bare-metal build keeps one (`sys_mmap_anon`, `sys_write_all`, `sys_clock_ns` in `runtime.asm`); we do not. The engine has six imports, all plain functions:

| Import | Provided by | Purpose |
| --- | --- | --- |
| `arena_alloc(size) -> ptr` | `runtime.s` | 64-byte-aligned memory, never freed and not cleared: the engine writes every buffer before it reads it |
| `par_matmul(W, x, out, M, K, n, stride)` | `smp.s` | Quantise each of `n` vectors once (`x` and `out` of each are `stride` bytes after the one before), a job a vector with `quant_x` over its blocks on all cores, then run `matmul_range` over all rows on all cores (one vector on four cores: `matmul_banks`, below) |
| `par_rowq(Wn, S, x, out, N, K, n, stride)`, `par_rowq_add` | `smp.s` | A layer's matmul from its row-scaled copy (D11): quantise the `n` vectors to 15 bits on all cores, then `rowq_range` over all rows on all cores; `par_rowq_add` adds the result to `out`. On the board the NPU takes the first rows of each (`npu.s`) |
| `par_attn(kv_base, pos, n_kv_heads)` | `smp.s` | Run `attn_range` over all kv heads on all cores; a kv head's query heads go with it |
| `par_silu(gate, up, n)` | `smp.s` | Run `silu_mul` over the `n` values on all cores |
| `par_head2(x, out)` | `smp.s` | The output layer for a greedy pick: quantise `x` as `par_matmul` does, `head2_range` over all rows on all cores, then `matmul_list` over the rows `head2_scan` listed |
| `par_head2_rows()` | `smp.s` | Once, at `model_init`: `head2_rows` builds the coarse copy on all cores |

The engine never prints and never reads the clock. `tok_bytes(id)` returns a pointer and a length, and the caller writes them to whichever port asked. Timing is taken in `kernel.s`.

The Linux test driver in `tests/` links `engine/*.o` and `smp.o`, and supplies `arena_alloc` (an `mmap` filled with `0xff`, so that reading an unwritten buffer cannot pass by luck), `cpu_off`, file mapping and output. In place of `smp_init` it starts threads with `clone`, each entering the same worker loop. No syscall appears in `engine/` or `smp.s`.

## 5. Boot and memory

### Entry

The image begins with the 64-byte arm64 Linux Image header, flags `0xa` (little-endian, 4 KiB pages, load anywhere). U-Boot's `booti` and QEMU `-kernel` both recognise it and enter with the device-tree pointer in x0. Bit 3 of the flags matters on the board: without it `booti` moves the image to the base of RAM, address 0, which is the firmware's.

`boot.s`, in order:

1. Mask interrupts. Save x0. Read `CurrentEL`.
2. If at EL2: set `HCR_EL2.RW`, enable FP/SIMD for lower levels, give EL1 the physical counter and the GIC's system registers, and `eret` to EL1.
3. Set the stack, clear BSS, enable FP/SIMD (`CPACR_EL1`). On the board, `board_init` then sets the cores' clock and the bus dividers (section 10), at EL1 with the MMU off.
4. Check `ID_AA64ISAR0_EL1` for dotprod and CRC32. If either is missing, print one line on the console UART and halt.
5. Fill the page table, set `MAIR`, `TCR`, `TTBR0`, then enable the MMU and both caches.
6. Point `VBAR_EL1` at the image's own first byte. Every exception prints its syndrome, return address and fault address, then halts. Interrupts stay masked for the life of the image, but for the LLM port's on the boot core (D13): its vector, the slot at `0x280`, branches to `llm_irq` in `drivers.s`.
7. Call `kernel_main` with the device-tree pointer.

**The vector table costs no bytes.** A vector table is 2 KiB, almost all of it padding, and must sit on a 2 KiB boundary. Both loaders run the image from a 2 MiB boundary (the card's script loads it at `0x0028_0000` and `booti` moves it up to `0x0040_0000`: a trap on 7 Dec 2026 reported its return address there), so the image's first 2 KiB serve as the table. With interrupts masked and nothing running below EL1, the only vectors that can be taken are the four "current level, own stack" slots at offsets `0x200` to `0x380`; `boot.s` places a branch at each with `.org` and fills the space between them with its own code and strings. Slot 0 is the Image header's branch to `_start`, which is never taken as a vector.

Secondary cores enter at a second label in `boot.s` and run steps 2, 3 (stack and FP only), and 5 (register loads only; the table is shared), then jump into the pool's worker loop. Every core therefore has the same FP, cache and translation state as the boot core, as upstream ensures for its APs.

### Address space

One translation table does the whole job. With 4 KiB pages and a 39-bit address space (`T0SZ` = 25), translation starts at level 1, where each of the 512 entries maps a 1 GiB block. The table is a single 4 KiB page in BSS.

| `BOARD` | Normal memory (cached, write-back) | Device memory | Unmapped |
| --- | --- | --- | --- |
| `radxa3w` | Entries 0-2 and 4-15: RAM from 0, up to 8 GiB of it | Entry 3: `0xC000_0000` to `0xFFFF_FFFF`, where the peripherals are from `0xFC00_0000` | The rest |
| `virt` | Entries 1-255: RAM starts at `0x4000_0000` | Entry 0: UART at `0x0900_0000` and the other devices | The rest |

The split is two pairs of constants in `board.inc`: the fill loop writes the normal entries, then the device entries over them, with no run-time decisions. Device memory is mapped execute-never.

On the board the fourth GiB holds peripherals and, on 4 GB and 8 GB boards, RAM up to `0xF000_0000`. A 1 GiB block cannot be both, so the block is device memory and `kernel_main` excludes it from the arena. That gives up to 768 MiB of RAM away, and saves a second table level.

### RAM and the arena

`fdt.s` lists the `/memory` ranges and what must not be used: the memory reservation block, `/reserved-memory` regions and the device tree itself. `kernel_main` adds everything from address 0 to the end of the image's BSS (the firmware is below the image, and so is the copy U-Boot loaded), the initrd, the GiB mapped as devices and, on the board, the NPU's memory. `runtime.s` then takes the **largest** remaining range as the arena, as upstream does.

Allocation is a bump pointer. Nothing is ever freed. In order:

1. **Model**: none of the arena. The loader (U-Boot on the board, QEMU's `-initrd` in tests) puts the 614 MiB file in RAM and the device tree says where; it is used in place.
2. **Engine buffers**: scratch vectors, RoPE tables, logits, and the KV cache. Upstream reports 449 MiB at the default context of 2,048.

On the board the card's script has U-Boot load the model at `0x0a20_0000`, so it ends at `0x307a_90c0`. The 8 GB board's device tree gives two ranges, `0x0020_0000` to `0xf000_0000` and `0x1_0000_0000` to `0x2_0000_0000`, and the arena is the second, 4,096 MiB. The 2 GB and 4 GB boards' trees have not been read.

Since D11 two more things take memory on the board. `kernel.s` takes `NPU_MEM`, 528 MiB at `0x3f00_0000`, out of the usable ranges before the arena is chosen: the NPU's register list, its vectors and sums, and 420 MiB of weights in its layout. It has no IOMMU set up, so all of it lies below 4 GiB. And `rowq_init` takes 420 MiB of the arena for the cores' row-scaled copies. Together with the engine's buffers that is about 870 MiB of arena; the board has 8 GiB, and an image that finds less stops at start-up with `fatal: not enough RAM`, as it will on a 1 GB or 2 GB board.

`NPU_MEM` is a fixed address, and the image does not choose where the loader puts the model. `npu_init` therefore uses the NPU only if the whole of `NPU_MEM` lies in one `/memory` range and no excluded range but its own touches it; otherwise the cores compute every row, as when the NPU does not answer. On the card the script's addresses keep it clear. (Found in the review of 9 Dec 2026: until then nothing checked.)

### Stacks and BSS

| Item | Size |
| --- | --- |
| Translation table | 4 KiB |
| Stacks | 64 x 16 KiB |
| Per-core done flags | 64 x 64 bytes |
| Quantised activations of one vector and their scales (`g_xq`, `g_xs`) | 16 KiB + 2 KiB |
| Context struct, option values, line buffer, frame buffers | about 12 KiB |
| The same for the other vectors of a batched prompt (after `g_xs`) | 628 KiB |
| Digits of the row-scaled layers' activations (`g_rqx`, `g_rqx1`), with the padding that places them | 268 KiB + 64 KiB, and up to 92 KiB before them |
| Two-stage output layer (`g_h2s`, `g_h2f`, `g_h2d`) | 64 KiB + 16 KiB + 8 KiB |
| The NPU's row of results (`g_npurow`) | 4 KiB |

2.07 MiB of BSS on the board (2,166,144 bytes on 9 Dec 2026), none of it stored in the image file. (Upstream's is 2.1 MiB, for the same reason: stacks for 64 cores.)

## 6. Parallelism

`smp.s` is upstream's `smp.asm` on ARM firmware interfaces: the same discovery-then-wake sequence, the same pool, the same partition. What changes is only where the facts come from (device tree instead of ACPI) and how a core is woken (PSCI instead of INIT-SIPI-SIPI).

| Step | Upstream `smp.asm` | Ours |
| --- | --- | --- |
| Discover cores | ACPI MADT: one Local APIC entry per core | Device tree: one `/cpus/cpu@N` node per core; its `reg` is the core's MPIDR affinity |
| Identify the boot core | Local APIC ID register | `MPIDR_EL1` |
| Wake a core | INIT, SIPI, SIPI through the Local APIC, into a real-mode trampoline | PSCI `CPU_ON(reg, entry, tid)` through the conduit named by `/psci` `method` (`smc` or `hvc`); the core arrives in 64-bit mode at our entry point |
| Per-core setup | Trampoline to long mode, then the boot core's FPU and paging state | `boot.s` secondary entry: EL1, FP, the shared translation table, caches |
| Wait for cores | Until all report in, or 150 ms | The same |
| Limits | 64 cores, `threads=N` | The same |

### Bring-up

`smp_init(max_threads)`, called once from `kernel_main`:

1. Walk `/cpus`. Record up to 64 affinity values; the one equal to this core's `MPIDR_EL1` is thread 0. The number found is `g_smp_total`.
2. If `threads=1` was given, wake nothing. Otherwise wake `min(total, threads) - 1` cores with `CPU_ON`, passing each its thread number, and giving each its own 16 KiB stack.
3. Each woken core runs the secondary entry in `boot.s`, increments `g_smp_online` atomically, and enters the worker loop.
4. Wait until `g_smp_online` reaches the target or 150 ms pass. The pool then uses the cores that are online; a core that failed to start is reported, not fatal.

The banner prints online and detected cores, as upstream's does. Nothing about core count or numbering is assembled into the image: the board's `reg` values (`0x000`, `0x100`, `0x200`, `0x300`) and QEMU's (`0`, `1`, `2`, ...) are both just what the device tree says.

### Pool

The pool is upstream's: lock-free, the boot core working alongside the others. One difference: a worker with no job sleeps in `wfe` and the publisher's `sev` wakes it, where upstream's workers spin; measured on the board, `/bench` is no slower for it.

- **Job block.** One shared record: weights, input, output, row count `M`, width `K`, on its own 64-byte line with the generation counter. `K = 0` marks an attention job, where `M` is the kv head count; `K = 1` a SiLU job, `M` in fours of values; `K = 2` the quantising of one input vector, `M` in 32-value blocks. `K = 3`, `4` and `5` are the output layer's jobs (D10): its first pass, `M` in fours of rows; the listed rows, `M` their count; and the building of its coarse copy, once. A bit above the low 32 of `K` marks a row-scaled job (D11), with the width still in the low half: bit 32 the rows, `M` in eights; bits 33 and 34 the two passes of quantising, `M` in sixteens of values; bit 38, on the board, the NPU's sums into results, `M` in fours of rows.
- **Publish.** The caller fills the job block and increments the generation with `ldaddal` (upstream: `lock xadd`), then `sev`.
- **Worker.** Reads the generation with `ldar`, with `wfe` between reads (upstream: plain load, sufficient under x86 ordering). On a change it checks the stop flag, runs its slice if its thread number is below the active count, and writes the generation it served to its own done flag with `stlr`. Each done flag has a 64-byte line to itself.
- **Boot core.** Runs slice 0, then spins on each worker's done flag in turn until it equals the new generation.
- **Partition.** Upstream's balanced split, unchanged: thread `t` of `n` takes rows `[ceil(t*M/n), ceil((t+1)*M/n))`, and the last thread ends at `M`. One job is split another way, not upstream's: a matmul of one vector on four cores, which is every matmul of a decode step. There thread `t` takes the rows whose weights start in quarter `t` of every 64 KiB of memory (`matmul_banks`). The board's memory has eight banks, 8 KiB of addresses to each in turn, and a bank serves one place at a time; with this split no two cores read from the same bank (docs/RADXA3W.md, 7 Dec 2026, night). The result is the same bytes, as for any split.
- **One thread.** With one active thread every job runs whole on the caller and no worker is told.
- **Stop.** `smp_stop` sets the stop flag and bumps the generation; each worker then calls PSCI `CPU_OFF`. It is called before power-off and reboot.

`par_matmul` quantises the input vectors once before publishing the matmul, as upstream's `tp_matmul_q8_0` does for its one. Upstream does that, and SiLU, on the calling core. On the RK3566 the calling core then spends most of the time fetching lines the other cores have just written, so both are pool jobs here, split so that a core mostly reads what it wrote (docs/RADXA3W.md, 7 Dec 2026). Attention is split by kv head, not query head: the query heads sharing a kv head walk its part of the cache together, a position at a time, so the cache is read once.

**Batched prefill (added 7 Dec 2026; not upstream's).** `forward_n` takes up to `BATCH` (32 since D11; 8 before) prompt tokens through the layers together, and splits a longer prompt into batches of about one size. Each matrix is read from memory once for the batch: `matmul_range` takes the rows 8 KiB of weights at a time and uses each chunk for every token's vector while it is in the L1 cache (since D11 the layers go through `engine/rowq.s`, which does the same in its own layout). Everything else runs a token at a time on that token's own set of buffers, so each token's arithmetic, and the reply, is what `forward` alone gives. Decode is `forward`, a batch of one. The console and the LLM port are polled once per batch during prefill.

**The output layer in two stages (added 8 Dec 2026; not upstream's; D10).** A decode step's last matmul is the output layer: 151,936 rows, 148 MiB read from memory for one number, the index of the largest logit. For a greedy pick (`temp` 0, the default) `forward` is asked for want_logits 2 and calls `par_head2` in place of `par_matmul`. `engine/head2.s` keeps the matrix a second time at half the size: each row at one scale, 64 of its columns as int8 (those with the largest final-norm gains, where the activations are largest) and the rest as 4-bit codes for sixteen levels. The first pass reads that copy against a 15-bit copy of the activations and gives every row an upper and a lower limit of its logit; the limits are proved in the file's header and cover the coarse weights, the 15-bit rounding and the float operations. Rows whose upper limit reaches the largest lower limit, 1,500 to 5,700 of them on the test prompts, are then computed by the kernel itself (`matmul_list`, which calls the kernel's row loop), so those logits are the same floats as before; every other row keeps its upper limit, which is below the largest logit. `argmax` therefore returns the token it returned before, ties included. Sampling (`temp` above 0) needs every logit and takes the whole matmul as before. On the board the output layer takes 12.1 ms a token in place of 21.0 (docs/RADXA3W.md, 8 Dec 2026).

**Row-scaled layers and the NPU (added 8 Dec 2026; not upstream's; D11).** A layer has four matmuls: q, k and v as one matrix of 4,096 rows, o, gate and up as one of 6,144, and down. At start-up `rowq_init` keeps each of the four a second time (`engine/rowq.s`): one scale a row, the largest of the row's block scales, and the weights rounded again to it. A matmul quantises its input vectors to 15 bits, two int8 digits a value with one scale a vector, so a row's result is one integer, 128 (w . h) + (w . l), times the two scales. Only those two multiplications round; the sums are the same in any order, on any number of cores, and from the NPU. The shipped engine (`ROWQ` 1, the default) reads the layers through `par_rowq`; the output layer and the embedding are as before.

On the board the RK3566's NPU takes a share of every one of these matmuls (`npu.s`). It multiplies int8 by int8 into int32, so a vector's two digits are two vectors to it and its two sums of a row are the two the cores add up. `npu_init` powers it and keeps the layers' weights a third time, in its layout, in memory set aside for it below 4 GiB (`NPU_MEM`, kept out of the arena; it reads and writes memory itself, so the cores clean what they write for it out of their caches and drop what it wrote before reading). For a matmul, `npu_plan` decides how many of the matrix's first rows it takes, the quantising job writes the digits a second time where it reads them, `npu_go` starts it, the cores compute the remaining rows, `npu_wait` waits for it, and a last pool job turns its sums into results (`rowq_fin`). The share is kept for each kind of matrix and each number of vectors, in 64ths of the rows, and moves by one after every matmul towards whoever ended last, so both end together. If the NPU does not answer within about a second it is reset and left alone until the next boot, and the cores compute its rows: the reply is the same, only slower. `BOARD=virt` has no NPU and its image holds none of this code.

On the board a 25-token prompt runs at 96.7 tok/s in place of 21.7, and decode at 13.2 in place of 12.56 (docs/RADXA3W.md, 8 Dec 2026). The price is rule 8's old form: the replies are this arithmetic's, not the reference engine's, and what checks them is in section 12.

Every row's result depends only on that row and the shared input, so output is identical at every thread count. That property is tested, not assumed: M2 checks 1 and 4 threads against the references, and M3 repeats it on QEMU at several `-smp` values.

## 7. Engine port

### Order

Routines are ported in dependency order, and each must pass its kernel vectors before the next is started: `math.s` leaf routines, then `matmul.s`, then `tokenizer.s`, then `transformer.s`. The vectors are in `tests/expected/kernels/` (27 kernels, recorded from jpr5's exact build), keyed by upstream's routine names; the runner maps them to ours.

### Inventory

Every routine exported by upstream `shared/`, with its fate. "A64 form" names the jpr5 file whose translation is the starting point for the rewrite.

**`math.asm`**

| Upstream routine | Fate | Our name | A64 form |
| --- | --- | --- | --- |
| `fast_expf_avx2` | Keep | `expf8` | `math.s` |
| `fast_expf_scalar` | Keep | `expf1` | `math.s` |
| `fast_sincos_f64` | Keep (RoPE tables) | `sincos64` | `math.s` |
| `fast_sincosf` | **Drop**: no caller anywhere in upstream | | |
| `log_f64`, `exp_f64` | Keep (RoPE frequencies) | `log64`, `exp64` | `math.s` |
| `init_rope_freqs` | Keep | `rope_init` | `math.s` |
| `compute_rope_cs` | Keep | `rope_cs` | `math.s` |
| `rope_apply_avx2` | Keep | `rope_apply` | `math.s` |
| `rmsnorm_avx2` | Keep | `rmsnorm` | `math.s` |
| `softmax_avx2` | Keep | `softmax` | `math.s` |
| `silu_mul_avx2` | Keep | `silu_mul` | `math.s` |
| `vec_add_avx2` | Keep | `vec_add` | `math.s` |
| `argmax_f32` | Keep | `argmax` | `math.s` |
| `sample_top_p` | Keep (`temp=`, `topp=`, `seed=`, GENERATE fields) | `sample_top_p` | `math.s` |

**`matmul.asm`**

| Upstream routine | Fate | Our name | A64 form |
| --- | --- | --- | --- |
| `matmul_set_fp16` | **Drop**: one format, FP16 scales always | | |
| `quantize_x_q8_0` | Keep | `quant_x` | `matmul.s` |
| `dequant_row_q8_0` | Keep, FP16 scales only | `dequant_row` | `matmul.s` |
| `matmul_q8_0_range`, `FAST_Q8=1`, v2 scales | Keep, in two bodies: exact (verification build) and `sdot` (shipped) | `matmul_range` | `matmul.s`: the `A64_EXACT=1` body and the variant-1 body |
| `matmul_q8_0_range`, v1 FP32 scales | **Drop** | | |
| `matmul_q8_0_range`, `FAST_Q8=0` | **Drop**; jpr5 never ported it either | | |
| `dot_f32_avx2` | Keep | `dot_f32` | `matmul.s` |
| `saxpy_f32_avx2` | Keep | `saxpy_f32` | `matmul.s` |
| `matmul_sse2.asm`, `sse2_compat.inc`, `isa.inc` | **Drop**: x86 instruction-set fallbacks | | |

The exact body is selected by one assemble-time symbol, `EXACT=1`, and is the only conditional in `engine/`. It exists because acceptance for M2, M3 and M6 is defined against it. If D3 holds up on real weights (the two bodies give the same bytes on the full model at every thread count), the exact body is deleted and with it the conditional.

**`tokenizer.asm`**

| Upstream routine | Fate | Our name | A64 form |
| --- | --- | --- | --- |
| `tok_encode_bpe` | Keep | `tok_encode` | `tokenizer.s`, without the `g_tok_pretok` branch |
| `tok_build_chat_prompt` | Keep | `tok_chat` | `tokenizer.s` |
| `tok_write_stdout` | Replace: returns bytes instead of writing them | `tok_bytes` | `tokenizer.s` |

**`transformer.asm`**

| Upstream routine | Fate | Our name | A64 form |
| --- | --- | --- | --- |
| `model_init`, bare-metal signature `(base, size, max_seq)` | Keep | `model_init` | `transformer.s` |
| `model_init`, Linux path (open, fstat, mmap) | **Drop** | | |
| `model_check` | Reduce to one check (D5) | inside `model_init` | |
| `model_free` | **Drop**: no caller on bare metal | | |
| `transformer_forward` | Keep, and batched for prefill | `forward`, `forward_n` | `transformer.s` |
| `gqa_attn_range` | Keep | `attn_range` | `transformer.s` |

**`threads.asm`, `syscalls.asm`**

| Upstream routine | Fate |
| --- | --- |
| `tp_init`, `tp_shutdown`, `tp_matmul_q8_0`, `tp_gqa_attn` (futex pool) | **Drop**. Upstream's bare-metal build replaces them with `smp.asm`; ours with `smp.s`. |
| `sys_*` | **Drop** (rule 4). |
| `str_len`, `str_eq`, `parse_u64`, `parse_f32`, `write_cstr`, `write_u64`, `write_f64_2dp` | Keep, in `runtime.s`, writing to the console instead of a file descriptor. |

**Left behind from jpr5**, as the plan lists, plus what this inventory found: run-time kernel selection (`q8sel.inc`), interleaved layouts (`q8il.inc`), the i8mm kernel, NUMA copies, Q4 (`q4.inc`, `q4il.inc`), Qwen3.5 and `.asmbin` v3 (`sigmoid_mul`, `scale_f32`, `conv4_step`, `deltanet_head`, `deltanet_heads_range`), the streaming loader and GGUF reader (`loader.s`, `gguf.s`), the pre-tokenizer (`pretok.s`, `unicode.inc`), the futex pool and its tuning knobs (`threads.s`), worker mode, the CLI (`main.s`), and the bare-metal UEFI platform.

### Exactness

The exact body must reproduce upstream's floating-point order instruction for instruction. The rules that matter, taken as facts from jpr5's design notes:

- Each x86 256-bit register maps to a fixed pair of 128-bit registers; lane positions are preserved.
- Fused stays fused (`vfmadd231ps` to `fmla`), separate stays separate (`vmulps` + `vaddps` to `fmul` + `fadd`).
- Reductions add in upstream's order: accumulators pairwise, then within each half, then low half plus high half.
- x86 `min`/`max` return the second operand on NaN or equal zeros; where that can matter, compare and select instead of `fmax`/`fmin`.
- `FPCR` stays at its reset value: round to nearest, no flush-to-zero.

## 8. Console and REPL

The console is the debug UART for input and output. Nothing above `drivers.s` knows how many sinks `con_putc` has.

REPL commands, as the plan lists them: `/clear`, `/new`, `/reset` (all three reset the conversation), `/think`, `/nothink`, `/bench`, `/help`, `/reboot`, `/halt`.

Bootargs, as the plan lists them: `prompt=`, `max_tokens=`, `ctx=`, `threads=`, `think=`, `raw=`, `single_turn=`, `temp=`, `topp=`, `seed=`, `print_tokens=`, `shutdown=`, plus ours: `llm_port=frames|text|off` and `llm_baud=N`.

Behaviour follows upstream: multi-turn chat on a persistent KV cache; each assistant turn closed with `<|im_end|>\n` (a reply cut at `max_tokens` has its last token fed first, then is closed the same way, since there is no `/more` to continue it); a stats line after each reply with prefill and decode rates and `ctx=X/N`; an automatic reset when `pos + n_prompt + 64 >= ctx`, announced on the console.

One generation loop, `generate` in `kernel.s`, serves both ports. It takes the text, the sampling settings, an output routine (console write or TOKEN frame) and a poll routine, which it calls before every forward pass and which stops the turn by returning non-zero. It fills in a 24-byte record of what happened; the console prints its statistics from the record, and the LLM port sends the same bytes as DONE's body. `raw=` and `single_turn=` are properties of the engine as booted and apply to both ports.

## 9. Serial protocol

This section fixes the bytes. `tools/llmserial.py` and `serial.s` are both written from it.

### Link

UART, 115200 8N1 by default, no flow control until M8. (The console UART is separate and stays at U-Boot's 1,500,000 baud.) All multi-byte integers are little-endian. Floats are IEEE-754 single precision.

### Frame

```
wire  = COBS( type | body | crc ) 0x00
type  : 1 byte
body  : 0 to 2,043 bytes
crc   : 4 bytes, CRC-32 (IEEE 802.3, as zlib.crc32) over type and body
```

- COBS is the standard encoding: the encoded bytes contain no zero, and a zero byte ends every frame. Runs of 254 non-zero bytes use code `0xFF`.
- The largest decoded frame is 2,048 bytes; its encoding is at most 2,058 bytes.
- **Resynchronisation.** A receiver that sees a zero byte treats what it has collected as one frame. If the frame fails COBS decoding, is shorter than 5 bytes, is too long, or fails the CRC, the receiver drops it and starts again after the zero. An empty frame (two zeros in a row) is ignored silently, so a host may send a zero to flush the line.

### Messages

Host to board:

| Type | Name | Body |
| --- | --- | --- |
| `0x01` | GENERATE | 16-byte header, then the user text in UTF-8 (1 to 2,027 bytes) |
| `0x02` | CANCEL | Empty |
| `0x03` | PING | Empty |

GENERATE header:

| Offset | Size | Field | Meaning |
| --- | --- | --- | --- |
| 0 | 1 | flags | Bit 0: reset the conversation first. Bit 1: think mode. Other bits must be zero. |
| 1 | 1 | reserved | Must be zero |
| 2 | 2 | max_tokens | 0 means the boot default |
| 4 | 4 | temperature | float; 0.0 means greedy |
| 8 | 4 | top_p | float; ignored when temperature is 0.0 |
| 12 | 4 | seed | Sampler seed; ignored when temperature is 0.0 |

The board applies the Qwen3 chat template. The host sends plain text.

Board to host:

| Type | Name | Body |
| --- | --- | --- |
| `0x81` | READY | 4 bytes: protocol version (1), threads, context length (2 bytes) |
| `0x82` | TOKEN | The raw bytes of one token, 1 or more. A token may end in the middle of a UTF-8 character; the host joins bytes before decoding. |
| `0x83` | DONE | 24 bytes, below |
| `0x84` | ERROR | 1 byte: error code |

DONE body:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 1 | Stop reason: 0 end of turn, 1 `max_tokens` reached, 2 cancelled, 3 context full |
| 1 | 1 | Reserved, zero |
| 2 | 2 | Prompt tokens prefilled for this request |
| 4 | 2 | Tokens generated |
| 6 | 2 | Context position after this request |
| 8 | 8 | Prefill time, nanoseconds |
| 16 | 8 | Decode time, nanoseconds |

Error codes:

| Code | Name | When |
| --- | --- | --- |
| 1 | BAD_FRAME | COBS, length or CRC failure |
| 2 | BAD_TYPE | Unknown message type |
| 3 | BAD_BODY | Wrong body length, reserved bits set, or empty text |
| 4 | BUSY | A frame other than CANCEL arrived during a generation, or the console is generating |
| 5 | CONTEXT_FULL | The prompt does not fit in what is left of the context and the reset flag is not set |

### Sequence

```
power-on            board: READY
PING                board: READY
GENERATE            board: TOKEN* DONE              or  board: ERROR
GENERATE, CANCEL    board: TOKEN* DONE(cancelled)
CANCEL while idle   ignored
```

- Every GENERATE is answered by exactly one DONE or one ERROR. A host that has seen neither is still owed one.
- **Context.** The console auto-resets when the context fills. The LLM port does not, because a program should not lose its conversation silently: it gets CONTEXT_FULL and resends with the reset flag.
- **Ownership.** The engine holds one KV cache. When a request comes from the other port than the last one, the cache is reset first and the console prints one line saying so. DONE's context position lets a host notice.
- **Receive rule.** A host sends nothing but CANCEL (7 bytes on the wire) until it has DONE; anything else is answered BUSY and was sent for nothing. The board does not depend on the host keeping this. Each received byte interrupts the boot core and is moved to a ring of 4,096 bytes (D13), which the port's poll empties: continuously when idle, once per forward pass while a generation runs (during a prompt, once per batch of up to 32 tokens), one frame a poll. A frame of any length sent during a generation therefore arrives whole. Only a host that sends more than the ring holds between two polls loses bytes: a ring's worth, and the frames after it arrive damaged and are answered BAD_FRAME. Until 9 Dec 2026 the bytes waited in the UART's 64-byte FIFO, and a frame longer than that sent during a generation was lost.
- **Errors during a generation.** A frame that arrives while a generation runs and is not a valid CANCEL is answered at once with ERROR (BUSY, or BAD_FRAME if it was damaged), in the middle of the TOKEN stream, and the generation goes on to its DONE. A host that keeps the receive rule can only meet BAD_FRAME when its CANCEL was damaged on the wire; it sends CANCEL again.
- **Cancel.** A reply cancelled during decode is closed in the cache like one cut at `max_tokens`, so the conversation can go on. A request cancelled during prefill leaves the conversation as it was before the request: DONE reports zero tokens generated, the number of prompt tokens that had gone in, and the old context position.

### Text mode

`llm_port=text` makes the LLM port's UART a second console, with no framing: everything the console prints goes to both UARTs, and a line may be typed on either. `llm_port=off` leaves the port untouched.

On the board the port takes header pins 16 and 18 at every boot unless `llm_port=off` is given: `llm_init` makes them UART4's, pulled up, whatever they were.

## 10. Board differences

Everything that differs between the two targets and is not in the device tree is a constant in `board.inc`, selected by `--defsym BOARD_RADXA3W=1`; without it the constants are `virt`'s (the Makefile passes `BOARD_VIRT=1` or `BOARD_VIRT_LLM=1`, and only the second is tested for):

| Constant | `radxa3w` | `virt` |
| --- | --- | --- |
| UART kind | 16550 (Synopsys DesignWare), registers 4 bytes apart | PL011 |
| Console UART base | `0xFE66_0000` (UART2), left at U-Boot's 1,500,000 baud | `0x0900_0000` |
| LLM UART base and clock | `0xFE68_0000` (UART4), 24 MHz: the crystal, which `llm_init` selects, with the pins' function (docs/RADXA3W.md, "The LLM port on the board") | none in QEMU 8.2.2 (D8) |
| Device entries of the translation table | 3 | 0 |
| Normal-memory entries | 0 to 15, less the device entry | 0 to 255, less the device entry |
| NPU's memory | `0x3F00_0000`, 528 MiB | none |
| Model source | initrd, loaded by U-Boot | initrd, loaded by QEMU |

The board's values were read from Linux's and U-Boot's sources for it (listed in the plan) and have all been used on the board since: the console on 7 Dec 2026, the NPU on 8 Dec, UART4 on 8 and 9 Dec (`docs/RADXA3W.md`).

A UART whose base is 0 is absent: `drivers.s` drops writes to it and reads nothing from it, with one test at run time and no conditional assembly. This is also how D8 is met. `BOARD=virt-llm` is the `virt` image with the two bases swapped, so that QEMU's one UART is the LLM port and there is no console; the protocol tests run on that image.

**The interrupt (D13).** `board.inc` names the interrupt controller, a GICv3 on both targets (`GICD`, `GICR` for the boot core's redistributor, and the LLM port's interrupt number, `IRQ_LLM`: 152 for UART4, 33 for `virt`'s PL011). QEMU's `virt` has a GICv2 unless asked; the protocol tests ask for `gic-version=3`, and the emulated Cortex-A55 run enters at EL2 as U-Boot does. `llm_init`, when the port carries frames, sets the UART to interrupt at each received byte and the GIC up from nothing: every other interrupt off (U-Boot leaves GPIO0's on), ours in group 1 and routed to this core (U-Boot leaves it routed to any), the core's interface on and unmasked. `llm_irq` takes and ends the interrupt without asking which it is, since only one is on, and empties the UART into the ring; `llm_getc` reads the ring. A device register is never written with a write-back addressing mode: KVM cannot emulate one. As a text console the port is polled like the console. The other cores never unmask.

**Two UART kinds.** The test double has PL011s and the board has 16550s, and QEMU's `virt` cannot be given a 16550. `drivers.s` therefore assembles its register access for one kind or the other with `.if UART_PL011`: the set-up routine, and the two status tests in the byte-out and byte-in routines. Everything above those few instructions is shared and tested in QEMU. The 16550 lines ran first on the board, on 7 Dec 2026. On the board `llm_init` also selects UART4's pins and states its clock, which U-Boot does not do.

**Clocks and voltages on the board (D12).** Who sets what, and whose figure it is:

| Setting | Set by | Value | Rockchip's |
| --- | --- | --- | --- |
| Cores | `board_init` | 1416 MHz, from the 816 MHz U-Boot leaves | The table's top rate for every RK3566 |
| Cores' supply | The card's script, with U-Boot's `regulator` | 1.025 V, from U-Boot's 1.000 V | The table's figure at 1416 MHz for the slowest chips; nothing in the image sets a voltage |
| Cluster's clock | `board_init` | 1416 MHz, undivided | Half the cores' rate: outside |
| Cluster's bus | `board_init` | Half the cluster's clock | The same |
| Memory port's clock | `board_init` | The DDR's clock, undivided | Undivided at 1056 MHz; halved above it: outside at 1332 MHz |
| Memory | The card's loader block | 1332 MHz | 1056 MHz for the RK3566: outside |
| NPU | Nobody | 600 MHz at 0.9 V, as U-Boot leaves it | Inside |

The image as built is for a card as built: started from Radxa's own loader it finds the memory at 1056 MHz and the cores at 1.000 V and runs, slower (`docs/RADXA3W.md`, 8 Dec 2026); started from a loader that sets the memory to 1560 MHz it hangs at the memory port's write. Nothing in the image reads the temperature or the chip's grade.

These, with `EXACT`, `ROWQ` and `NPU_CHECK`, are the only uses of conditional assembly. `ROWQ=0` assembles `engine/transformer.s` as the verification engine, the layers through `par_matmul` in upstream's arithmetic; it is never in an image that ships. `NPU_CHECK=1` is the board's verification image (section 12). The NPU's code is assembled for `BOARD_RADXA3W` only, as the board's clock words are.

## 11. Size

Stripped bytes of `.text` plus `.rodata`. The estimates were made before the code was written, from the sizes of the equivalent upstream and jpr5 objects, less what is dropped. They are estimates and not limits (rule 2 as reworded on 9 Dec 2026); the measured sizes are in `docs/RADXA3W.md`, "Size".

| File | Estimate | Basis |
| --- | --- | --- |
| `boot.s` | 1,500 | |
| `fdt.s` | 900 | |
| `drivers.s` | 1,600 | 1,048 with the interrupt and its ring (9 Dec 2026, D13), 260 of them |
| `runtime.s` | 1,800 | jpr5's string and number helpers are 880 |
| `smp.s` | 1,100 | |
| `kernel.s` | 6,000 | Upstream's largest file; mostly strings and option parsing |
| `serial.s` | 1,400 | |
| `engine/math.s` | 3,400 | jpr5: 4,360 including the Qwen3.5 routines |
| `engine/matmul.s` | 1,400 | jpr5 exact build: 4,116 including Q4 |
| `engine/tokenizer.s` | 800 | jpr5: 764 |
| `engine/transformer.s` | 4,500 | jpr5: 7,076 including v3 and Qwen3.5 |
| `engine/head2.s` | 3,000 | Added 8 Dec 2026 (D10); measured, 2,936 |
| `engine/rowq.s` | 2,900 | Added 8 Dec 2026 (D11); measured, 2,800 |
| `npu.s` | 2,300 | Added 8 Dec 2026 (D11), board only; measured, 2,328, of which the register list is 968 and the check that its memory is free 96 (9 Dec 2026) |
| **Total** | **32,600** | Without the Pi design's framebuffer console and SD driver. Measured on 9 Dec 2026: 24,140 |

For scale: upstream's x86 image is 27,164 bytes, and jpr5's Linux engine alone is 53,680. Until 9 Dec 2026 the total had a budget of 40,000 and each file's estimate was a line to stay under. Tim Ellis replaced that with the rule as it now stands: "as minimal as possible to enable optimum performance without losing quality". What is asked of a change is that it says what its bytes buy.

## 12. Tests

All test code is in `tests/` and none of it is linked into the image.

| Test | What it proves | From |
| --- | --- | --- |
| Kernel vectors | Each engine routine matches the oracle byte for byte | M2 |
| Engine parity | The five prompts match `tests/expected/parity/` at 1 and 4 threads, natively and under `qemu-aarch64 -cpu cortex-a55`. Since D11 this is the verification engine's test (below) | M2 |
| Two-stage output layer (`tests/head2.py`, in `make test`) | On 126 random cases (matrix shapes, outliers, a zero vector, one clear winner, shares of 1, 3 and 4): what `engine/head2.s` leaves in the logits has the kernel's largest logit in the same place; every row is the kernel's float bit for bit or an upper limit of it below the largest. With the shipped and the verification kernel, natively and on an emulated Cortex-A55. The parity runs above take this path too | 8 Dec 2026 |
| Row-scaled kernel (`tests/rowq.py`, in `make test`) | `engine/rowq.s` against a statement of its arithmetic in numpy, byte for byte: the conversion of a matrix and of one row, the quantising of 1 to 32 vectors, the matmul set and added at each thread split, and the NPU's sums into results. 316 cases natively (some on the real model's matrices), 266 on an emulated Cortex-A55 | 8 Dec 2026 (D11) |
| Verification engine (`ROWQ=0`, in `make test`) | The engine with the layers in upstream's arithmetic matches `tests/expected/parity/` on the five prompts, with the verification kernel and with the `sdot` kernel. Everything of the shipped engine but the layers' matmuls is this code | 8 Dec 2026 (D11) |
| Shipped engine (`make test`, `make refs`) | The five prompts match `tests/expected/rowq/`, its own recorded replies, at 1, 2, 3, 4 and 8 threads. `make refs` records them, and refuses unless 1 and 4 threads agree. The QEMU and protocol tests below compare with these recordings | 8 Dec 2026 (D11) |
| NPU against the cores (`make BOARD=radxa3w NPU_CHECK=1`, on the board) | In this image the cores compute every row and each result of the NPU is compared with theirs bit for bit; `/bench` prints the tasks, the results compared and how many differed. On the lab build: 346,639,104 results, none different; on main's: 103,605,696, none different (docs/RADXA3W.md, 8 Dec 2026) | 8 Dec 2026 (D11) |
| Image checks | No relocations; GNU `as` and clang produce the same image; nothing from the dropped list; no syscall in `engine/` or `smp.s` | M2 |
| QEMU boot (`make test-qemu`, `make test-qemu-a55`) | Under KVM at 1, 4 and 7 cores: the five prompts as batch boots, and a console session typed at the prompt (two reference prompts, `/clear`, `/think`, `/nothink`, a follow-up turn, `/halt`); boots that must stop with a message. Under an emulated Cortex-A55 entered at EL1 and at EL2, 1 and 4 cores: batch boots | M3 |
| Protocol (`make test-serial`, `make test-serial-a55`) | On the `virt-llm` image through `tools/llmserial.py`: every message, every error code, cancel in prefill and decode, corrupted frames and resynchronisation, every single-bit flip of a frame, fuzz, a 1,000-request soak on the real model, `llm_port=text` and `off` | M4 |
| Hardware | The same scripts over real serial ports, with logs saved under `tests/logs/`. `tests/protocol.py --port DEVICE` runs the protocol checks of the main boot on a board started with `threads=4 max_tokens=5` | M5 onward; the protocol on 8 Dec 2026 |

The full 614 MiB model runs natively in `make test`. Under `qemu-aarch64 -cpu cortex-a55` the five prompts take about five minutes at 4 threads, so that run is its own target, `make test-a55`, and no synthetic model is needed.

## 13. Not yet known

- The RAM layout and reservations on 2 GB and 4 GB boards, and whether the image runs on a 4 GB board at all.
- Whether any other Radxa ZERO 3W runs the card's settings (D12).
- Why the board lost power once during a soak on the LLM port (`docs/RADXA3W.md`, 9 Dec 2026).
- What a board with a boot loader on its eMMC does with the card.

Known since this list was written: U-Boot loads the 614 MiB initrd intact, in 53 s from FAT, but not from an `extlinux.conf` (gate G1; docs/CARD-INTERNALS.md); the 8 GB board's RAM layout (section 5); UART4's registers, its 64-byte FIFO and its 24 MHz clock; U-Boot leaves the cores at 816 MHz.
