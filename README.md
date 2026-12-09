# llm.asm-radxa3w

Qwen3-0.6B chat on a bare Radxa ZERO 3W: an SD card that boots the board straight into the model, with no operating system, in 24 KB of A64 assembly.

It is a port of [llm.asm](https://github.com/alesha-pro/llm.asm) by Alexey Fateev (alesha-pro), of its bare-metal system [02-baremetal-os](https://github.com/alesha-pro/llm.asm/tree/main/02-baremetal-os), to the Rockchip RK3566 (four Cortex-A55 cores and an NPU). The engine came by way of the A64 translation in [jpr5/llm.asm](https://github.com/jpr5/llm.asm) by Jordan Ritter. The design, the engine, the model format and the console are upstream's; what is new here is the board underneath, the NPU, the faster arithmetic for the layers and the port for programs.

- **24,140 bytes** of code and constants.
- **96.7 tok/s** reading a 25-token prompt and **13.2 tok/s** writing the reply. llama.cpp under Linux on the same board and model gave 37.2 and 6.4.
- **About a minute** from power-on to the `asm-llm>` prompt on the serial console.
- A second serial port carries a framed protocol for programs, with a Python client, `tools/llmserial.py`.

Before you rely on it:

- It has run on one board, the 8 GB one.
- The card runs the memory and the cores' path to it faster than Rockchip specifies for this chip.
- The shipped image's replies are its own, not the reference engine's: the layers' weights are rounded a second time for speed. A verification build matches the reference byte for byte.

## Start here

**To make a card and run it: [docs/CARD.md](docs/CARD.md).** Four steps, commands to paste.

**[docs/RADXA3W.md](docs/RADXA3W.md)** is the full guide: how it is built, running it in QEMU, the card's layout, the console's commands and settings, the protocol, speed, size, and what has and has not been verified.

```bash
make BOARD=radxa3w     # the board's image
make model             # fetch Qwen3-0.6B and convert it
make parts             # fetch the board's boot loader, from Radxa's image
make card              # the SD card as a file
make run               # or: the same program in QEMU, at a chat prompt
```

Neither the model nor the board's boot loader is in this repository, and no card image is published: `make model` and `make parts` fetch them from their owners and check them, and you build the card yourself.

| | |
| --- | --- |
| [docs/CARD.md](docs/CARD.md) | Making the card, step by step |
| [docs/CARD-INTERNALS.md](docs/CARD-INTERNALS.md) | What those steps fetch, check and build, for engineers |
| [docs/RADXA3W.md](docs/RADXA3W.md) | The guide, and below it the log of what was done and measured |
| [docs/DESIGN.md](docs/DESIGN.md) | The design, its decisions and the protocol's bytes |
| [docs/PLAN.md](docs/PLAN.md) | The plan and the eight design rules |
| [NOTICE](NOTICE) | Credits: where each file comes from, and the two projects it is built on |
| [LICENSE](LICENSE) | MIT |
| [sdcard/README.txt](sdcard/README.txt) | The sheet that goes on the card, for whoever is handed one |

## Licence and credit

MIT. Copyright (c) 2026 Timothy Ellis, Fyrby Additive Manufacturing & Engineering, and, for the work this is a port of, Copyright (c) 2026 Alexey Fateev (alesha-pro). Both notices are in [LICENSE](LICENSE); [NOTICE](NOTICE) says file by file what came from where.

The model, Qwen3-0.6B, is Alibaba Cloud's Qwen team's, under Apache-2.0. The card also carries Radxa's and Rockchip's boot loader and a device tree from Radxa's kernel, under their own licences; the guide lists them.
