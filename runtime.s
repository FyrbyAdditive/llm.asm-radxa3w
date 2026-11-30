// ============================================================================
// runtime.s -- memory and numbers.
//
//   void  arena_init(void)           take the largest free range of RAM
//   void *arena_alloc(u64 bytes)     64-byte aligned, never freed, not
//                                    cleared; halts with a message if full
//   void  fatal(const char *msg)     print and halt
//   u64   parse_u64(const char *s)   decimal digits; x1 = first other byte
//   float parse_f32(const char *s)   [-]digits[.digits]
//   void  put_u64(u64 v)             decimal, to the console
//   void  put_f2(double v)           v >= 0 with two decimals
//   void  put_hex(u64 v)             a space and 16 hex digits
//   g_arena                          next free byte, end, size when chosen
//
// Free RAM is /memory from the device tree, less every range in g_excl:
// the tree, its reservations, the image, the model. The arena is a bump
// pointer, as upstream's.
//
// Origin: after alesha-pro/llm.asm 02-baremetal-os/runtime.asm and
// shared/syscalls.asm (MIT). parse_f32 and put_f2 keep upstream's arithmetic,
// so "temp=0.7" gives the same float and timings print the same digits.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"

        .text

// void arena_init(void)
// For each RAM range, walk it from the bottom: step over any excluded range
// that covers the cursor, then the free stretch runs to the next excluded
// range or the end. Keep the longest. x12, x13: best base and size.
fn arena_init
        adrl    x0, g_ram
        ldr     x1, [x0], #8
        mov     x12, #0
        mov     x13, #0
1:      cbz     x1, 6f
        ldp     x2, x3, [x0], #16               // cursor, size
        add     x3, x2, x3                      // end
        sub     x1, x1, #1
2:      adrl    x4, g_excl
        ldr     x5, [x4], #8
        mov     x10, x3                         // where the free stretch ends
        mov     w11, #0
3:      cbz     x5, 4f
        ldp     x6, x7, [x4], #16
        add     x7, x6, x7
        sub     x5, x5, #1
        cmp     x2, x7
        b.hs    3b                              // behind us
        cmp     x2, x6
        b.lo    31f
        mov     x2, x7                          // we are inside it: step over
        mov     w11, #1
        b       3b
31:     cmp     x6, x10                         // ahead of us: it bounds the stretch
        csel    x10, x6, x10, lo
        b       3b
4:      cbnz    w11, 2b                         // the cursor moved: look again
        cmp     x2, x3
        b.hs    1b
        sub     x9, x10, x2
        cmp     x9, x13
        b.ls    5f
        mov     x12, x2
        mov     x13, x9
5:      mov     x2, x10
        cmp     x2, x3
        b.lo    2b
        b       1b
6:      add     x9, x12, #63
        and     x9, x9, #~63
        add     x10, x12, x13
        adrl    x11, g_arena
        stp     x9, x10, [x11]
        str     x13, [x11, #16]
        ret

// void *arena_alloc(u64 bytes)
fn arena_alloc
        adrl    x9, g_arena
        ldp     x10, x11, [x9]
        add     x0, x0, #63
        and     x0, x0, #~63
        add     x12, x10, x0
        cmp     x12, x11
        b.hi    1f
        str     x12, [x9]
        mov     x0, x10
        ret
1:      adr     x0, s_oom
        // falls through
fn fatal
        bl      con_puts
        b       cpu_halt

// u64 parse_u64(const char *s)
fn parse_u64
        mov     x1, x0
        mov     x0, #0
        mov     x10, #10
1:      ldrb    w9, [x1]
        sub     w9, w9, #'0'
        cmp     w9, #9
        b.hi    2f
        madd    x0, x0, x10, x9
        add     x1, x1, #1
        b       1b
2:      ret

// float parse_f32(const char *s)
// Summed in double, digit by digit, each fraction digit weighted by a
// running 0.1 * 0.1 * .., as upstream.
fn parse_f32
        movi    d0, #0
        fmov    d1, #10.0
        ldrb    w10, [x0]
        cmp     w10, #'-'
        cinc    x0, x0, eq
1:      ldrb    w9, [x0]
        sub     w9, w9, #'0'
        cmp     w9, #9
        b.hi    2f
        fmul    d0, d0, d1
        scvtf   d2, w9
        fadd    d0, d0, d2
        add     x0, x0, #1
        b       1b
2:      cmp     w9, #'.' - '0'
        b.ne    4f
        ldr     d4, k_tenth
        fmov    d3, d4
3:      ldrb    w9, [x0, #1]!
        sub     w9, w9, #'0'
        cmp     w9, #9
        b.hi    4f
        scvtf   d2, w9
        fmul    d2, d2, d3
        fadd    d0, d0, d2
        fmul    d3, d3, d4
        b       3b
4:      cmp     w10, #'-'
        b.ne    5f
        fneg    d0, d0
5:      fcvt    s0, d0
        ret

// void put_f2(double v)
fn put_f2
        push2   x29, x30
        push2   x19, x20
        ldr     d1, k_100
        fmul    d0, d0, d1
        fmov    d1, #0.5
        fadd    d0, d0, d1
        fcvtzs  x9, d0
        cmp     x9, #0
        csel    x9, x9, xzr, ge
        mov     x10, #100
        udiv    x0, x9, x10
        msub    x19, x0, x10, x9                // hundredths
        bl      put_u64
        mov     w0, #'.'
        bl      con_putc
        mov     x10, #10
        udiv    x0, x19, x10
        msub    x19, x0, x10, x19
        bl      put_u64
        mov     x0, x19
        pop2    x19, x20
        pop2    x29, x30
        // falls through: the last digit

// void put_u64(u64 v)
fn put_u64
        stp     x29, x30, [sp, #-48]!
        add     x1, sp, #48                     // digits, last first
        mov     x2, #0
        mov     x10, #10
1:      udiv    x9, x0, x10
        msub    x11, x9, x10, x0
        add     w11, w11, #'0'
        strb    w11, [x1, #-1]!
        add     x2, x2, #1
        mov     x0, x9
        cbnz    x0, 1b
        mov     x0, x1
        mov     x1, x2
        bl      con_write
        ldp     x29, x30, [sp], #48
        ret

// void put_hex(u64 v)
fn put_hex
        push2   x29, x30
        push2   x19, x20
        mov     x19, x0
        mov     w0, #' '
        bl      con_putc
        mov     w20, #60
1:      lsr     x9, x19, x20
        and     w9, w9, #15
        adr     x10, s_hex
        ldrb    w0, [x10, x9]
        bl      con_putc
        subs    w20, w20, #4
        b.ge    1b
        pop2    x19, x20
        pop2    x29, x30
        ret

        .section .rodata
        .balign 8
k_tenth:        .quad   0x3fb999999999999a      // 0.1
k_100:          .quad   0x4059000000000000      // 100.0
s_hex:          .ascii  "0123456789abcdef"
s_oom:          .asciz  "\nfatal: not enough RAM\n"

        .bss
        .balign 8
        .global g_arena
g_arena:        .space  24
