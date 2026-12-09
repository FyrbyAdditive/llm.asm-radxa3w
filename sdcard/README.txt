llm.asm-radxa3w: Qwen3-0.6B chat on a Radxa ZERO 3W, on bare metal
===================================================================

This card boots a Radxa ZERO 3W straight into a chat with the Qwen3-0.6B
language model. There is no operating system on it. The program that runs the
model is 24 KB of AArch64 assembly; it uses the four Cortex-A55 cores and the
RK3566's NPU.

What you need
-------------
- A Radxa ZERO 3W with 8 GB of memory. It was built and measured on one such
  board. 1 GB and 2 GB boards do not have room for it and say so; 4 GB is
  untried. A board with a system on its eMMC storage may start from the
  eMMC's boot loader and not this card's; that is untried too.
- A 3.3 V USB serial adapter that can do 1,500,000 baud (FTDI FT232R does).
  The board has no screen output from this card: everything is on the serial
  console.
- A heatsink is a good idea. The cores run at full load and nothing on this
  card watches the temperature.

Wiring, on the 40-pin header
----------------------------
  pin 6   ground          to the adapter's ground
  pin 8   board transmit  to the adapter's RX
  pin 10  board receive   to the adapter's TX
Terminal settings: 1500000 baud, 8 data bits, no parity, 1 stop bit, no flow
control. For example:  picocom -b 1500000 /dev/ttyUSB0
If the board does not start (its green light stays off), take the adapter's
wires off the header and plug the power in again: an adapter can feed the
board through its pins and keep it from starting.

Use
---
Put the card in, connect the serial adapter, power the board. The boot loader
prints for a few seconds, then reads the model from the card, which takes
about a minute with nothing printed. Then:

  ==============================================================
    llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly
    cores : 4 online of 4
  ...
  asm-llm>

Type a message and press Enter. Commands:

  /clear     start a new conversation
  /think     let the model reason before it answers;  /nothink  turns it off
  /bench     a fixed prompt, with the speed printed
  /reboot    restart        /halt   stop; then it is safe to cut the power
  /help      this list

After each reply a line shows the speed. On the board it was measured on, a
25-token prompt is read at about 96 tokens a second and the reply is written
at about 13 tokens a second.

Settings
--------
The file settings.txt on this card has one line, starting "bootargs=". Words
added to it are settings, for example:
  bootargs=threads=4 max_tokens=256 temp=0.7 seed=7
Known words: prompt= max_tokens= ctx= threads= think= temp= topp= seed=
print_tokens= shutdown=. Keep it one line of plain text. Without the file the
card starts with threads=4.

A port for programs
-------------------
There is a second serial port, for programs instead of people: pin 18 is the
board's transmit and pin 16 its receive, at 115200 baud. It does not speak
text but frames with a checksum; tools/llmserial.py in the project's
repository is a client for it ("llmserial.py /dev/ttyUSB0 chat"). The card
takes these two pins at every boot. Add llm_port=off to settings.txt to leave
them alone.

What is on the card, and whose it is
------------------------------------
  image.img                  llm.asm-radxa3w, the program, by Timothy Ellis,
                             Fyrby Additive Manufacturing & Engineering. It is
                             a port of llm.asm by Alexey Fateev (alesha-pro),
                             github.com/alesha-pro/llm.asm, by way of the A64
                             translation of it by Jordan Ritter,
                             github.com/jpr5/llm.asm. MIT licence.
  LICENSE.txt                that licence, with both copyright notices.
  model.asmbin               Qwen3-0.6B by Alibaba Cloud's Qwen team, Apache-2.0
                             licence, weights rounded to 8 bits and repacked.
  rk3566-radxa-zero-3w.dtb   the board's description, from Radxa's Linux kernel
                             package 6.1.84-10-rk2410 (GPL-2.0).
  boot.scr                   tells the boot loader what to load. Its text is
                             readable inside the file; edit settings.txt, not
                             this.
  settings.txt               the settings above.
  before the partition       the board's boot loader as Radxa ships it:
                             Rockchip's memory set-up (DDR blob v1.23) and
                             Trusted Firmware (BL31 v1.45), both Rockchip
                             binaries from their rkbin collection, and Radxa's
                             build of U-Boot 2017.09 (GPL-2.0; source at
                             github.com/radxa/u-boot).

Two things on this card are faster than what Radxa and Rockchip ship, and
are outside what Rockchip specifies for this chip:
- The memory set-up is changed to run the memory at 1332 MHz, where the stock
  setting for the RK3566 is 1056 MHz.
- The program clocks the path the cores read memory through at the cores'
  1416 MHz, where Rockchip runs it at half that.
Both were soaked on one board. On another board they may not hold; a board
that does not start, or gives garbled replies, is the sign. The cores' supply
is set to 1.025 V, which is Rockchip's figure for this speed. Nothing here is
written to the board itself: take the card out and the board is as it was.
