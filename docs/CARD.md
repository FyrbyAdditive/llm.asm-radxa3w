# Make the card, step by step

This page takes you from nothing to a Radxa ZERO 3W that boots into a chat with the Qwen3-0.6B language model. You copy and paste about ten commands. No programming is needed.

You build the card yourself because it needs three things that belong to other people and are not in this repository: the language model, the board's boot loader, and the board's hardware description. The commands below download each of them from its owner and check that you got exactly the files this project was tested with.

Allow about half an hour, most of it downloads.

## What you need

Hardware:

- A **Radxa ZERO 3W with 8 GB of memory**. The 1 GB and 2 GB boards cannot hold the model. The 4 GB board has not been tried.
- A **microSD card**, 1 GB or larger. Everything on it will be erased.
- A **USB card reader**, if your computer has no card slot.
- A **USB serial adapter** that works at 3.3 V and at 1,500,000 baud, with three jumper wires. Adapters built on the FTDI FT232R chip do. The board shows nothing on a screen: you talk to it through this adapter.
- The board's **USB-C power supply**, 5 V.
- A **heatsink** on the board's main chip is a good idea. The chip runs at full load and nothing watches its temperature.

A computer:

- Running **Ubuntu 24.04** or a recent Debian. Other Linux systems should work but have not been tried. Windows and macOS have not been tried.
- With **15 GB of free disk space** and an internet connection. About 3 GB is downloaded.

These steps were run, start to finish, on an `aarch64` computer with Ubuntu 24.04. The variant for an ordinary `x86_64` PC uses the same tools under other names and built the identical program on that computer, but it has not been run on an `x86_64` PC.

## Step 1. Install the tools

Open a terminal and paste this line. It asks for your password.

```bash
sudo apt install git make binutils clang python3 python3-numpy curl xz-utils gdisk dosfstools e2fsprogs picocom
```

Now find out what kind of computer you have:

```bash
uname -m
```

- If it prints `aarch64`, go to step 2.
- If it prints `x86_64` (most PCs), paste this line too:

  ```bash
  sudo apt install binutils-aarch64-linux-gnu
  ```

  and remember that you have an `x86_64` computer: steps 3 and 6 have one extra word for you.

## Step 2. Get this project

```bash
git clone https://github.com/FyrbyAdditive/llm.asm-radxa3w.git
cd llm.asm-radxa3w
```

Every command from here on is typed in this `llm.asm-radxa3w` folder. If you close the terminal, open a new one and type `cd llm.asm-radxa3w` again before you go on.

## Step 3. Build the program

On an `aarch64` computer:

```bash
make BOARD=radxa3w
```

On an `x86_64` computer:

```bash
make BOARD=radxa3w CROSS=aarch64-linux-gnu-
```

The last line it prints should be:

```text
24140 build/radxa3w/image.img
```

The number may differ if the program has changed since this page was written. An error message means a tool from step 1 is missing.

## Step 4. Get the language model

```bash
make model
```

This downloads Qwen3-0.6B from Hugging Face (1.5 GB) and converts it with the original project's converter, which it also downloads. It ends with:

```text
models/qwen3-0.6b-q8_0.asmbin: OK
```

`OK` means the model is exactly the one this project was tested with. If the download stops halfway, type `make model` again: it carries on where it stopped.

## Step 5. Get the board's boot loader

```bash
make parts
```

This downloads Radxa's own system image for the board (1.4 GB) and takes two small pieces out of it. It takes a few minutes and ends with:

```text
cardparts: the boot loader and the device tree are in build/parts, checked.
```

If the download stops halfway, type `make parts` again.

## Step 6. Build the card image

On an `aarch64` computer:

```bash
make card
```

On an `x86_64` computer:

```bash
make card CROSS=aarch64-linux-gnu-
```

It ends with a line like:

```text
build/card/llm-radxa3w.img: 678428672 bytes, partition of 630 MiB at sector 32768
```

The file `build/card/llm-radxa3w.img` is the whole card, as one file of 647 MB.

## Step 7. Write the image to the card

**This erases the card. Written to the wrong device, it erases that device instead. Go slowly.**

1. With the card **not** in the computer, type:

   ```bash
   lsblk -d -o NAME,SIZE,MODEL,TRAN
   ```

2. Put the card in. Wait five seconds. Type the same command again:

   ```bash
   lsblk -d -o NAME,SIZE,MODEL,TRAN
   ```

3. One line is new. That line is your card. Check that its SIZE is your card's size. Its NAME is what you need, for example `sda` or `mmcblk0`.

   If no line is new, or you are not sure which one it is, stop here. Do not guess.

4. Type the next two commands with your card's name in place of `sdX`, in both. The first may print `not mounted`, which is fine. The second takes about a minute and shows how far it has got.

   ```bash
   sudo umount /dev/sdX*
   sudo dd if=build/card/llm-radxa3w.img of=/dev/sdX bs=4M conv=fsync status=progress
   ```

5. When the prompt comes back, take the card out.

If you would rather use a program with windows and buttons, Raspberry Pi Imager ("Use custom" image) and balenaEtcher ("Flash from file") both write a `.img` file to a card and only offer removable drives. This project has only used the `dd` command above.

## Step 8. Connect the serial adapter

The board has a row of 40 pins. Radxa's page shows which pin has which number: <https://docs.radxa.com/en/zero/zero3/hardware-design/hardware-interface>. Find pins 6, 8 and 10 there before you connect anything.

**Do not connect anything to pins 2 and 4. They carry 5 V and can destroy the adapter.**

Set the adapter to 3.3 V if it has a switch or jumper for that. Then connect three wires:

| Board pin | Adapter pin |
| --- | --- |
| 6 | GND |
| 8 | RX (sometimes written RXD) |
| 10 | TX (sometimes written TXD) |

Leave the adapter's other pins unconnected, in particular the ones marked 5V, 3V3 or VCC.

For the first power-on, **leave the wires off the board**: an adapter can feed the board through these pins and stop it from starting.

## Step 9. Start it

1. Plug the adapter into the computer and type:

   ```bash
   sudo picocom -b 1500000 /dev/ttyUSB0
   ```

   It should end with `Terminal ready`. If it says there is no such file, the adapter has another name; `ls /dev/ttyUSB* /dev/ttyACM*` shows which.

2. Put the card in the board.
3. Plug in the board's power. A green light on the board comes on shortly after.
4. Put the three wires on pins 6, 8 and 10.
5. Wait. The board reads the model from the card for about a minute and prints nothing while it does. Then this appears:

   ```text
   ==============================================================
     llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly
     cores : 4 online of 4
     arena : 4096 MiB
     model : 613 MiB, 28 layers, ctx=2048
   ==============================================================

   asm-llm>
   ```

   If you put the wires on late and see nothing, press Enter: the `asm-llm>` line appears again.

6. Type a question and press Enter. The answer is written a few words a second.

   `/help` lists the commands. `/bench` runs a speed test: about 96 tokens a second for reading the question and about 13 for writing the answer.

7. To stop, type `/halt` and then unplug the power. To leave picocom, press Ctrl-A and then Ctrl-X.

## If something goes wrong

| What you see | What to do |
| --- | --- |
| Nothing at all, and Enter does nothing | Check that the card is in the board. Check that the green light is on. Check the wires: board 8 to adapter RX, board 10 to adapter TX, board 6 to GND. |
| The green light never comes on | Unplug the power, take the wires off pins 8 and 10, plug the power in again, and put the wires back after the light is on. |
| Garbled characters | The terminal's speed is wrong. It must be 1500000. Some adapters cannot do that speed; those built on the FT232R can. |
| Text from the boot loader, but `asm-llm>` never comes, even after three minutes | Do step 7 again, in case the card was badly written. If it is the same, your board may not run its memory as fast as this card sets it. See below. |
| Answers are nonsense, or the board hangs in the middle of an answer | The same. See below. |
| `make model` or `make parts` ends with a message that a file is not the tested one | The download was damaged, or its owner has changed the file. Delete the folder the message names and run the command again. |

**About speed, and other boards.** This card sets the board's memory and one of its internal clocks faster than the chip's maker specifies. That is where a good part of its speed comes from, and it was tested for hours on one board. Another board may not manage it. The signs are in the table above. Nothing is written to the board itself: take the card out and the board is as it was. [RADXA3W.md](RADXA3W.md), under "The card", explains the settings and how to build a card on the maker's own.

## What next

- Change settings, such as longer answers, by editing the one line in `settings.txt` on the card. `README.txt` on the card lists the words you can use.
- Let a program talk to the model over a second serial port: see "The port for programs" in [RADXA3W.md](RADXA3W.md).

## Whose work this is

The program is a port of [llm.asm](https://github.com/alesha-pro/llm.asm) by Alexey Fateev, by way of the A64 translation by Jordan Ritter, to this board by Timothy Ellis, Fyrby Additive Manufacturing & Engineering. MIT licence. The model is Qwen3-0.6B by Alibaba Cloud's Qwen team, Apache-2.0. The boot loader and the hardware description are Radxa's and Rockchip's, under their own terms. The card you build carries all three; this repository carries only the first.
