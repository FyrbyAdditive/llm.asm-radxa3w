// ============================================================================
// drivers.s -- the two UARTs, timer, PSCI. Everything is polled.
//
//   void uart_init(void)                the console UART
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
//   u64  timer_ns(void)                 nanoseconds since the counter started
//   u64  psci(u32 fn, u64 a, u64 b, u64 c)
//   void cpu_off(void), cpu_halt(void), sys_off(void), sys_reset(void)
//
// A UART whose address in board.inc is 0 is absent: writes to it are dropped
// and nothing is ever read from it. The console PL011 keeps the baud rate the
// firmware set; the LLM port's is set here.
//
// Origin: written fresh, after alesha-pro/llm.asm 02-baremetal-os/drivers.asm
// (MIT) in its interface: polled serial, console write, line input, a
// nanosecond timer, power-off and reset.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"

        .equ    UART_DR, 0x00
        .equ    UART_FR, 0x18                   // bit 4 receive empty, bit 5 transmit full
        .equ    UART_IBRD, 0x24
        .equ    UART_FBRD, 0x28
        .equ    UART_LCRH, 0x2c
        .equ    UART_CR, 0x30
        .equ    LINE_MAX, 1024

        .text

// void llm_init(u64 baud, u64 text)
fn llm_init
        ldr     x9, k_llm
        cbz     x9, 2f
        cbz     x1, 1f
        adrl    x10, g_text
        str     x9, [x10]
1:      str     wzr, [x9, #UART_CR]
        ldr     x10, k_clk8                     // divisor in 64ths, rounded:
        udiv    x10, x10, x0                    // (8 clock / baud + 1) / 2
        add     x10, x10, #1
        lsr     x11, x10, #7
        str     w11, [x9, #UART_IBRD]
        ubfx    x11, x10, #1, #6
        str     w11, [x9, #UART_FBRD]
        b       on

fn uart_init
        ldr     x9, k_con
        cbz     x9, 2f
        str     wzr, [x9, #UART_CR]
on:     mov     w10, #0x70                      // 8 bits, FIFOs
        str     w10, [x9, #UART_LCRH]
        mov     w10, #0x301                     // enable, transmit, receive
        str     w10, [x9, #UART_CR]
2:      ret

// void llm_putc(u8 c)                          Uses x9, x10, x12 only.
fn llm_putc
        ldr     x9, k_llm
        mov     w10, w0
        // falls through
// tx: send w10 on the UART at x9, if there is one. Uses x12.
tx:     cbz     x9, 2f
1:      ldr     w12, [x9, #UART_FR]
        tbnz    w12, #5, 1b
        str     w10, [x9, #UART_DR]
2:      ret

// s64 llm_getc(void)                           Uses x9, x10 only.
fn llm_getc
        ldr     x9, k_llm
        // falls through
// rx: x0 = a byte from the UART at x9, or -1. Uses x10.
rx:     mov     x0, #-1
        cbz     x9, 1f
        ldr     w10, [x9, #UART_FR]
        tbnz    w10, #4, 1f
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
k_clk8:         .quad   UART_LLM_CLK * 8
k_1e9:          .quad   1000000000
s_erase:        .asciz  "\b \b"

        .bss
        .balign 8
        .global g_line
g_line: .space  LINE_MAX                        // the line being typed
        .space  8                               // and its length
g_text: .space  8                               // the LLM port's UART when it is a console
