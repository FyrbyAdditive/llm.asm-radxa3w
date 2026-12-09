# Make the card

About half an hour, most of it downloads. What the commands do: [CARD-INTERNALS.md](CARD-INTERNALS.md).

## You need

- A Radxa ZERO 3W, the **8 GB** one, with its 5 V USB-C power supply. A heatsink helps.
- A microSD card, 1 GB or more. It gets erased.
- A USB serial adapter: 3.3 V, 1,500,000 baud (FT232R-based ones work), and three jumper wires.
- A computer with Ubuntu 24.04 or a recent Debian, and 15 GB free.

## 1. Build the card image

```bash
sudo apt install git make binutils binutils-aarch64-linux-gnu clang python3 python3-numpy curl xz-utils gdisk dosfstools e2fsprogs picocom
git clone https://github.com/FyrbyAdditive/llm.asm-radxa3w.git
cd llm.asm-radxa3w
make model
make parts
make card
```

It ends with:

```text
build/card/llm-radxa3w.img: 678428672 bytes, partition of 630 MiB at sector 32768
```

If a download stops, run the same command again. It carries on where it stopped.

## 2. Write it to the card

**This erases whatever device you name.**

1. Card out. Run `lsblk -d -o NAME,SIZE,MODEL,TRAN`.
2. Card in. Run it again. The new line is the card, for example `sda`. If you cannot tell which line is new, stop.
3. With the card's name in place of `sdX`:

   ```bash
   sudo umount /dev/sdX*
   sudo dd if=build/card/llm-radxa3w.img of=/dev/sdX bs=4M conv=fsync status=progress
   ```

## 3. Wire the adapter

| Board pin | Adapter |
| --- | --- |
| 6 | GND |
| 8 | RX |
| 10 | TX |

**Nothing goes on pins 2 and 4: they carry 5 V.** Set the adapter to 3.3 V and leave its power pins unconnected. [Where the pins are](https://docs.radxa.com/en/zero/zero3/hardware-design/hardware-interface).

## 4. Boot

```bash
sudo picocom -b 1500000 /dev/ttyUSB0
```

Card in the board, power on. After about a minute:

```text
==============================================================
  llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly
  cores : 4 online of 4
  arena : 4096 MiB
  model : 613 MiB, 28 layers, ctx=2048
==============================================================

asm-llm>
```

Type a question and press Enter. `/help` lists the commands. `/halt` before you unplug. Ctrl-A then Ctrl-X leaves picocom.

## If it does not work

| You see | Do |
| --- | --- |
| Nothing, and Enter does nothing | Card in the board? Green light on? Board 8 to adapter RX, 10 to TX, 6 to GND? |
| The green light stays off | Pull the wires off pins 8 and 10, replug the power, put them back once the light is on. |
| Garbage characters | The speed must be 1500000. Not every adapter can do it. |
| `No such file` from picocom | `ls /dev/ttyUSB* /dev/ttyACM*` shows the adapter's name. |
| Boot loader text, but no `asm-llm>` after three minutes | Write the card again. If it is the same, see the note below. |
| Nonsense answers, or it hangs mid-answer | See the note below. |
| `make` says a file is not the tested one | Delete the folder the message names and run the command again. |

**Note.** The card runs the board's memory faster than the chip's maker specifies, tested on one board. A board that cannot keep up fails as in those two rows. Nothing is written to the board: take the card out and it is as it was. [CARD-INTERNALS.md](CARD-INTERNALS.md) has the settings.

Settings are one line in `settings.txt` on the card; `README.txt` beside it lists them. Credits and licence: [README.md](../README.md).
