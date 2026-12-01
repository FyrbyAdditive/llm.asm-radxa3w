# llm.asm-pi: status and results

This file records what has been built and verified, milestone by milestone. It becomes the project's README-style guide in M9. Nothing here has run on a Raspberry Pi yet: milestones 0 to 4 need only the development machine.

Development machine: aarch64, Ubuntu 24.04, 20 cores (Cortex-X925 and A725), KVM available. GNU binutils 2.42, clang 18.1.3, QEMU 8.2.2.

## Milestones

| | Milestone | State |
| --- | --- | --- |
| M0 | Workstation, repository, oracle | Done |
| M1 | Design document | Reviewed 30 Nov 2026 |
| M2 | Engine port | Done |
| M3 | Bare metal on QEMU `virt` | Done, awaiting review |
| M4 | LLM serial port in QEMU | Not started |
| M5 to M9 | On the Pi | Need the bench |

## Verified

All comparisons are byte for byte against the oracle: jpr5/llm.asm@251f38d, exact build, on Qwen3-0.6B Q8_0 exported with upstream's exporter (`.asmbin` SHA-256 `14dc92c1...2796`).

| What | How | Result |
| --- | --- | --- |
| 19 engine routines | Kernel vectors, natively and under `qemu-aarch64 -cpu cortex-a76` | Match |
| Engine as a Linux program, five parity prompts | Verification kernel at 1 and 4 threads; shipped `sdot` kernel at 1, 2, 3, 4, 8 threads | Match |
| The same under an emulated Cortex-A76 | Both kernels, 4 threads | Match |
| Image in QEMU under KVM, five prompts from bootargs | 1 and 4 cores; one prompt at 7 cores | Match |
| Image in QEMU under KVM, console session | Two reference prompts with `/clear` and `/think` between, a follow-up turn, `/halt` | Match; conversation continues |
| Image with the verification kernel, under KVM | Five prompts and the session, 4 cores | Match |
| Image under an emulated Cortex-A76 (`-cpu cortex-a76`), entered at EL1 and at EL2 | Five prompts at 4 cores at each level; one prompt at 1 core at each level; the console session at EL2 | Match |
| Sampling (`temp=0.7 topp=0.9 seed=7`) | Image under KVM against the oracle, 40 tokens | Same tokens |
| Failure paths | No model; 1 GiB of RAM | Stops with a message |

## Not verified

- Anything on a Raspberry Pi 5. Every Pi address in `board.inc` is still the plan's claim.
- More than 7 cores, and a core that fails to start.
- The exception handler's output (no test raises an exception).
- `raw=1` and `single_turn=1` beyond a smoke run.

## Size

Bytes of code and constants per file in the `BOARD=virt` image, after M3.

| File | Bytes | Budget |
| --- | --- | --- |
| `boot.s` | 900 | 1,500 |
| `fdt.s` | 1,053 | 900 |
| `drivers.s` | 428 | 1,600 |
| `runtime.s` | 692 | 1,800 |
| `smp.s` | 644 | 1,100 |
| `kernel.s` | 2,649 | 6,000 |
| `engine/math.s` | 2,168 | 3,400 |
| `engine/matmul.s` | 956 | 1,400 |
| `engine/tokenizer.s` | 436 | 800 |
| `engine/transformer.s` | 1,508 | 4,500 |
| **Image** | **11,452** | 40,000 |

`fdt.s` is over its line by 153 bytes: the property and node names it looks for are 150 bytes of strings. Still to come: `serial.s`, `fbcon.s` and font, the Pi's second UART and mailbox in `drivers.s`, and `sd.s` if gate G1 requires it.

## Speed

Not a result for the Pi. For orientation only, the image under KVM on the development machine decodes at roughly 90 to 115 tok/s on 4 cores and 23 tok/s on 1.

## Log

**M0.** Oracle built, model exported, references and kernel vectors recorded, hello image booted in QEMU. Found: QEMU 8.2.2 `virt` has one PL011; PSCI is `hvc` when entered at EL1 and `smc` at EL2.

**M1.** `docs/DESIGN.md` reviewed. D1 to D8 accepted; D9 added: cores are discovered from the device tree and started as upstream does.

**M2.** Engine ported: `math.s`, `matmul.s`, `tokenizer.s`, `transformer.s`, and the pool half of `smp.s`. The shipped `sdot` kernel gives the same bytes as the verification kernel on the real model.

**M3.** Platform written: `boot.s`, `fdt.s`, `drivers.s`, `runtime.s`, bring-up in `smp.s`, `kernel.s`. First boot under KVM came up with 4 of 4 cores and the oracle's tokens.
