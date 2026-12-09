// ============================================================================
// drivers.s -- the two UARTs, timer, PSCI. Everything is polled, but for the
// LLM port's received bytes, which an interrupt moves to memory.
//
//   void board_init(void)               the console UART, and the CPU clock
//   void con_putc(u8 c)                 newline is sent as CR LF
//   void con_write(const u8 *p, u64 n)
//   void con_puts(const char *s)
//   s64  con_line(void)                 poll the console once: -1 until a line
//                                       is complete, then its length; the
//                                       text is in g_line, NUL-terminated
//   void llm_init(u64 baud, u64 text)   the LLM port's UART; with text set it
//                                       becomes a second console: con_putc
//                                       writes to both and con_line reads both
//   void llm_putc(u8 c)                 one raw byte to the LLM port
//   s64  llm_getc(void)                 one byte from it, or -1 if none waits
//   llm_irq                             the interrupt's entry (boot.s)
//   u64  timer_ns(void)                 nanoseconds since the counter started
//   u64  psci(u32 fn, u64 a, u64 b, u64 c)
//   void cpu_off(void), cpu_halt(void), sys_off(void), sys_reset(void)
//
// A UART whose address in board.inc is 0 is absent: writes to it are dropped
// and nothing is ever read from it. The console UART keeps the baud rate the
// firmware set; the LLM port's is set here.
//
// Received bytes of the LLM port (D13). The engine runs for up to 12 ms
// between two places where the port could be polled (the output layer's
// first pass; measured on the board, 9 Dec 2026), a byte takes 87 us at
// 115200 baud, the UART holds 64, and no flow-control pin of any UART is
// on the board's header. So when the port carries frames, each received
// byte interrupts the boot core, and llm_irq moves it to g_ring, RING bytes
// that llm_getc empties. A host that sends more than RING bytes between two
// polls loses a ring's worth; the frames that follow are damaged and are
// answered as damaged. The GIC is used by its system registers (GICv3), set
// up from nothing: every other interrupt is switched off, ours is group 1,
// routed to this core, and this core takes any priority. As a text console
// the port is polled like the other.
//
// The RK3566's cores are raised from the 816 MHz U-Boot leaves to 1416 MHz,
// the rate the RK3566T is sold for. Nothing here touches vdd_cpu: U-Boot
// leaves 1.000 V and the card's boot script (sdcard/boot.cmd) sets 1.025 V,
// Rockchip's figure for the slowest chips at this rate. At 1608 MHz and
// 1.000 V the cores misexecute the matmul kernel, and at 1.050 V they do
// within two minutes (docs/RADXA3W.md). The cluster's own clock, which
// everything a core reads from memory passes through, is set to the same
// 1416 MHz: Rockchip runs it at half the cores' rate, and at half this image
// gives a tenth fewer tokens a second. That is outside Rockchip's settings,
// on the evidence of one board. Its bus to the rest of the chip stays at
// half of that; undivided it hangs the board. Nothing here reads the
// temperature.
//
// The port the chip reads memory through (clk_msch) is clocked from the DDR's
// clock, undivided. Rockchip's DDR set-up divides it by two when the DDR runs
// faster than the 1056 MHz it gives the RK3566, and the half is then all that
// memory can deliver: with the DDR at 1332 MHz, 4.9 GB/s against 8.0 with
// this write (docs/RADXA3W.md). At 1056 MHz the write changes nothing. With
// the DDR at 1560 MHz the port does not run undivided, at 780 MHz: the board
// hangs at this write.
//
// The UARTs are PL011s on QEMU's virt machine and 16550s (Synopsys
// DesignWare) on the RK3566; board.inc says which, and the register access
// here is assembled for the one or the other.
//
// Origin: written fresh, after alesha-pro/llm.asm 02-baremetal-os/drivers.asm
// (MIT) in its interface: polled serial, console write, line input, a
// nanosecond timer, power-off and reset.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"

        .if     UART_PL011
        .equ    UART_DR, 0x00
        .equ    UART_FR, 0x18                   // bit 4 receive empty, bit 5 transmit full
        .equ    UART_IBRD, 0x24
        .equ    UART_FBRD, 0x28
        .equ    UART_LCRH, 0x2c
        .equ    UART_CR, 0x30
        .equ    UART_IMSC, 0x38                 // bit 4 receive interrupt, bit 6 its timeout
        .else
        .equ    UART_DR, 0x00                   // and the divisor's low byte
        .equ    UART_DLH, 0x04                  // the divisor's high byte
        .equ    UART_IER, 0x04                  // bit 0: interrupt at a received byte
        .equ    UART_FCR, 0x08
        .equ    UART_LCR, 0x0c
        .equ    UART_LSR, 0x14                  // bit 0 byte received, bit 5 transmit free
        .equ    UART_USR, 0x7c                  // read: ends the interrupt of a write while busy
        .equ    CRU, 0xfdd20000                 // the RK3566's clock unit
        .equ    CRU_APLL0, 0x000                // the cores' PLL: multiplier, first divider
        .equ    CRU_APLL1, 0x004                // dividers; bit 10 locked, bit 13 off
        .equ    CRU_MODE, 0x0c0                 // bits 1:0: 0 crystal, 1 PLL
        .equ    CRU_SEL2, 0x108                 // the cluster's clock: source, divider
        .equ    CRU_SEL3, 0x10c
        .equ    CRU_SEL4, 0x110
        .equ    CRU_SEL5, 0x114                 // bits 12:8: the cluster's bus divider
        .equ    CRU_SEL10, 0x128                // bits 1:0: the memory port's clock divider
        .equ    CRU_SEL58, 0x1e8                // bits 13:12: UART4's clock; 2 is the crystal
        .equ    CRU_GATE28, 0x370               // bit 8 UART4's bus clock off, bit 11 its baud clock
        .equ    GRF, 0xfdc60000                 // the RK3566's pin and option registers
        .equ    GRF_MUX3B, 0x048                // GPIO3_B0 to B3: 4 bits of function each
        .equ    GRF_PULL3B, 0x0a4               // GPIO3_B0 to B7: 2 bits each; 1 pulls up
        .equ    GRF_SEL3, 0x30c                 // bit 14: UART4 on its second set of pins
        .endif
        .equ    LINE_MAX, 1024
        .equ    RING, 4096                      // a power of two; a frame is at most 2059

        .text

        .if     UART_PL011
// void llm_init(u64 baud, u64 text)
fn llm_init
        ldr     x9, k_llm
        cbz     x9, 2f
        cbz     x1, 1f
        adrl    x10, g_text
        str     x9, [x10]
1:      str     wzr, [x9, #UART_CR]
        ldr     x10, k_clk                      // divisor in 64ths, rounded:
        lsl     x10, x10, #3                    // (8 clock / baud + 1) / 2
        udiv    x10, x10, x0
        add     x10, x10, #1
        lsr     x11, x10, #7
        str     w11, [x9, #UART_IBRD]
        ubfx    x11, x10, #1, #6
        str     w11, [x9, #UART_FBRD]
        cbnz    x1, on                          // a console is polled
        mov     w11, #0x50
        str     w11, [x9, #UART_IMSC]
        mov     x13, x30
        bl      gic
        mov     x30, x13
        b       on

fn board_init
        ldr     x9, k_con
        cbz     x9, 2f
        str     wzr, [x9, #UART_CR]
on:     mov     w10, #0x70                      // 8 bits, FIFOs
        str     w10, [x9, #UART_LCRH]
        mov     w10, #0x301                     // enable, transmit, receive
        str     w10, [x9, #UART_CR]
2:      ret
        .else
// void llm_init(u64 baud, u64 text): UART4 on header pins 16 and 18, which
// U-Boot leaves as inputs pulled down, and its clock, which U-Boot leaves as
// set here. After rk3568_mux_route_data and the bank tables in Linux's
// pinctrl-rockchip.c and the UART4 branches in its clk-rk3568.c (GPL-2.0),
// for the registers' places only.
fn llm_init
        mov     x9, #GRF
        adr     x10, t_llm
        mov     w13, #5
0:      ldp     w11, w12, [x10], #8
        str     w12, [x9, x11]
        subs    w13, w13, #1
        b.ne    0b
        ldr     x9, k_llm
        cbz     x1, 1f
        adrl    x10, g_text
        str     x9, [x10]
1:      ldr     x10, k_clk                      // divisor, rounded:
        add     x10, x10, x0, lsl #3            // (clock + 8 baud) / 16 baud
        lsl     x11, x0, #4
        udiv    x10, x10, x11
        mov     w11, #0x83                      // 8 bits, and open the divisor
        str     w11, [x9, #UART_LCR]
        and     w11, w10, #0xff
        str     w11, [x9, #UART_DR]
        lsr     w11, w10, #8
        str     w11, [x9, #UART_DLH]
        mov     w11, #0x03                      // 8 bits, no parity, 1 stop bit
        str     w11, [x9, #UART_LCR]
        mov     w11, #0x07                      // FIFOs on and empty
        str     w11, [x9, #UART_FCR]
        cbnz    x1, 2f                          // a console is polled
        mov     w11, #1
        str     w11, [x9, #UART_IER]
        b       gic
2:      ret

// void board_init(void): the console UART is left as U-Boot set it,
// 1,500,000 baud, 8N1. The cores' PLL is set again for 1416 MHz: the bus
// dividers for that rate first, then the cores on the 24 MHz crystal while
// the PLL is off, and back when it has locked. Called with the MMU off.
// After rk3568_armclk_set_clk and rk3036_pll_set_rate in Rockchip's U-Boot
// (drivers/clk/rockchip, GPL-2.0), in the order of the writes only; the
// values are from its rate tables, but for the cluster's clock, which those
// tables divide by two.
fn board_init
        mov     x9, #CRU
        adr     x10, t_clk
        mov     w13, #10
1:      ldp     w11, w12, [x10], #8
        str     w12, [x9, x11]
        subs    w13, w13, #1
        b.ne    1b
2:      ldr     w11, [x9, #CRU_APLL1]
        tbz     w11, #10, 2b                    // locked
        ldp     w11, w12, [x10]
        str     w12, [x9, x11]
        ret

// Register and value; the high half of a value says which bits to write.
        .balign 4
t_llm:  .long   CRU - GRF + CRU_SEL58, 0x30002000       // UART4's clock: the 24 MHz crystal
        .long   CRU - GRF + CRU_GATE28, 0x09000000      // its bus and baud clocks on
        .long   GRF_PULL3B, 0x003c0014                  // pins 16 and 18 pulled up
        .long   GRF_SEL3, 0x40004000                    // UART4 on its second set of pins
        .long   GRF_MUX3B, 0x0ff00440                   // GPIO3_B1 its receive, B2 its transmit
t_clk:  .long   CRU_SEL10, 0x00030000           // the memory port: the DDR's clock, undivided
        .long   CRU_SEL5, 0x1f000100            // the cluster's bus to the chip: half its clock
        .long   CRU_SEL2, 0x830f0000            // the cluster: the cores' PLL, undivided
        .long   CRU_SEL3, 0x1f1f0505            // debug and GIC clocks: a sixth
        .long   CRU_SEL4, 0x1f1f0505            // peripheral clocks: a sixth
        .long   CRU_MODE, 0x00030000            // cores on the crystal
        .long   CRU_APLL1, 0x20002000           // PLL off
        .long   CRU_APLL0, 0x7fff2076           // 24 MHz x 118 / 2
        .long   CRU_APLL1, 0x11ff1041           // / 1 / 1, no fraction
        .long   CRU_APLL1, 0x20000000           // PLL on
        .long   CRU_MODE, 0x00030001            // cores on the PLL
        .endif

// void llm_putc(u8 c)                          Uses x9, x10, x12 only.
fn llm_putc
        ldr     x9, k_llm
        mov     w10, w0
        // falls through
// tx: send w10 on the UART at x9, if there is one. Uses x12.
tx:     cbz     x9, 2f
        .if     UART_PL011
1:      ldr     w12, [x9, #UART_FR]
        tbnz    w12, #5, 1b
        .else
1:      ldr     w12, [x9, #UART_LSR]
        tbz     w12, #5, 1b
        .endif
        str     w10, [x9, #UART_DR]
2:      ret

// s64 llm_getc(void): the oldest byte in g_ring. Uses x9, x10 only.
fn llm_getc
        adrl    x9, g_ring
        ldp     w0, w10, [x9, #-8]              // where llm_irq writes, where we read
        cmp     w0, w10
        mov     x0, #-1
        b.eq    1f
        ldrb    w0, [x9, x10]
        add     w10, w10, #1
        and     w10, w10, #RING - 1
        str     w10, [x9, #-4]
1:      ret

// llm_irq: the interrupt. Every byte the LLM port's UART holds goes to g_ring.
// It is the only one enabled, so it is not asked which; it is taken and
// ended at once, and the UART lets go of the line when it is empty.
fn llm_irq
        stp     x9, x10, [sp, #-32]!
        stp     x11, x12, [sp, #16]
        mrs     x9, icc_iar1_el1
        msr     icc_eoir1_el1, x9
        ldr     x9, k_llm
        adrl    x10, g_ring
        ldr     w12, [x10, #-8]
1:
        .if     UART_PL011
        ldr     w11, [x9, #UART_FR]
        tbnz    w11, #4, 2f
        .else
        ldr     w11, [x9, #UART_LSR]
        tbz     w11, #0, 2f
        .endif
        ldr     w11, [x9, #UART_DR]
        strb    w11, [x10, x12]
        add     w12, w12, #1
        and     w12, w12, #RING - 1
        b       1b
2:      str     w12, [x10, #-8]
        .if     UART_PL011 == 0
        ldr     w11, [x9, #UART_USR]
        .endif
        ldp     x11, x12, [sp, #16]
        ldp     x9, x10, [sp], #32
        eret

// gic: let the LLM port's interrupt, and no other, reach this core. The
// redistributor woken is the first, the boot core's. Uses x10-x12.
gic:    ldr     x10, k_gicd
        mov     w11, #0x12                      // on: group 1, routed by affinity
        str     w11, [x10]
        mov     w11, #-1                        // every interrupt off (no write-back
        mov     x12, #0x180                     // at a device: KVM cannot emulate it)
1:      str     w11, [x10, x12]
        add     x12, x12, #4
        tst     x12, #0x7f
        b.ne    1b
        mov     w12, #1 << (IRQ_LLM % 32)
        str     w12, [x10, #0x080 + IRQ_LLM / 32 * 4]   // ours: group 1, where that is ours to say,
        mrs     x11, mpidr_el1
        bic     x11, x11, #0xff000000
        str     x11, [x10, #0x6000 + IRQ_LLM * 8]       // to this core,
        str     w12, [x10, #0x100 + IRQ_LLM / 32 * 4]   // on
        add     x10, x10, #GICR - GICD
        str     wzr, [x10, #0x14]               // the redistributor awake,
        add     x10, x10, #0x10000
        mov     w11, #-1
        str     w11, [x10, #0x180]              // the core's own interrupts off
        mov     x11, #7
        msr     icc_sre_el1, x11                // the GIC by system registers
        isb
        mov     x11, #0xff
        msr     icc_pmr_el1, x11                // any priority
        mov     x11, #1
        msr     icc_igrpen1_el1, x11
        msr     daifclr, #2
        ret

// rx: x0 = a byte from the UART at x9, or -1. Uses x10.
rx:     mov     x0, #-1
        cbz     x9, 1f
        .if     UART_PL011
        ldr     w10, [x9, #UART_FR]
        tbnz    w10, #4, 1f
        .else
        ldr     w10, [x9, #UART_LSR]
        tbz     w10, #0, 1f
        .endif
        ldr     w0, [x9, #UART_DR]
        and     x0, x0, #0xff
1:      ret

// void con_putc(u8 c)                          Uses x9-x12, x16, x17 only.
fn con_putc
        mov     x11, x30
        cmp     w0, #'\n'
        b.ne    1f
        mov     w10, #'\r'
        bl      2f
1:      mov     w10, w0
        bl      2f
        ret     x11
2:      mov     x16, x30                        // to every console there is
        ldr     x9, k_con
        bl      tx
        adrl    x9, g_text
        ldr     x9, [x9]
        bl      tx
        ret     x16

fn con_puts
        mov     x1, #-1                         // up to the NUL
        // falls through
fn con_write
        mov     x13, x0
        mov     x14, x1
        mov     x15, x30
1:      cbz     x14, 3f
        ldrb    w0, [x13], #1
        cmn     x14, #1
        b.ne    2f
        cbz     w0, 3f                          // con_puts: stop at the NUL
        add     x14, x14, #1
2:      sub     x14, x14, #1
        bl      con_putc
        b       1b
3:      ret     x15

// s64 con_line(void)
fn con_line
        push2   x29, x30
        push2   x19, x20
        ldr     x9, k_con
        bl      rx
        tbz     x0, #63, 1f
        adrl    x9, g_text
        ldr     x9, [x9]
        bl      rx
        tbnz    x0, #63, 8f                     // nothing received
1:      mov     w1, w0
        adrl    x19, g_line
        ldr     x20, [x19, #LINE_MAX]           // length so far
        cmp     w1, #'\r'
        ccmp    w1, #'\n', #4, ne
        b.eq    3f
        cmp     w1, #0x7f
        ccmp    w1, #8, #4, ne
        b.eq    2f
        cmp     w1, #' '                        // other control characters: ignore
        b.lo    7f
        cmp     x20, #LINE_MAX - 1
        b.hs    7f
        strb    w1, [x19, x20]
        add     x20, x20, #1
        mov     w0, w1
        bl      con_putc                        // echo
        b       7f
2:      cbz     x20, 7f                         // backspace
        sub     x20, x20, #1
        adr     x0, s_erase
        bl      con_puts
        b       7f
3:      strb    wzr, [x19, x20]                 // end of line
        mov     w0, #'\n'
        bl      con_putc
        mov     x0, x20
        str     xzr, [x19, #LINE_MAX]
        b       8f
7:      str     x20, [x19, #LINE_MAX]
        mov     x0, #-1
8:      pop2    x19, x20
        pop2    x29, x30
        ret

// u64 timer_ns(void)
fn timer_ns
        mrs     x9, cntpct_el0
        mrs     x10, cntfrq_el0
        ldr     x11, k_1e9
        udiv    x12, x9, x10                    // whole seconds, then the rest,
        msub    x13, x12, x10, x9               // so the product cannot overflow
        mul     x0, x12, x11
        mul     x13, x13, x11
        udiv    x13, x13, x10
        add     x0, x0, x13
        ret

// u64 psci(u32 fn, u64 a, u64 b, u64 c): by the method the device tree names.
fn psci
        adrl    x9, g_psci_smc
        ldr     w9, [x9]
        cbz     w9, 1f
        smc     #0
        ret
1:      hvc     #0
        ret

fn sys_reset
        mov     w0, #9
        b       1f
fn sys_off
        mov     w0, #8
        b       1f
fn cpu_off
        mov     w0, #2
1:      movk    w0, #0x8400, lsl #16            // PSCI 0x8400_00xx
        bl      psci
        // falls through if the call returns
fn cpu_halt
1:      wfi
        b       1b

        .section .rodata
        .balign 8
k_con:          .quad   UART_CON
k_llm:          .quad   UART_LLM
k_gicd:         .quad   GICD
k_clk:          .quad   UART_LLM_CLK
k_1e9:          .quad   1000000000
s_erase:        .asciz  "\b \b"

        .bss
        .balign 8
        .global g_line
g_line: .space  LINE_MAX                        // the line being typed
        .space  8                               // and its length
g_text: .space  8                               // the LLM port's UART when it is a console
        .space  8                               // g_ring's two places, u32 each: written, read
g_ring: .space  RING                            // the LLM port's received bytes
