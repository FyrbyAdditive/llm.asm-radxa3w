// ============================================================================
// tests/kt.s -- kernel vector driver (Linux, test-time only).
//
// Reads a stream of records on stdin, calls one engine routine per record and
// writes each record's output bytes to stdout. tests/kernels.py compares that
// with the oracle's bytes; ops 30 to 34 are this tree's own, for
// tests/rowq.py, and op 40, for tests/head2.py. The record layout is the one
// the vectors in
// tests/expected/kernels were recorded with (jpr5/llm.asm aarch64/tests):
//
//   +0  u64 op        +8  u64 record length    +16 u64 offset of the output
//   +24 u64 output length                      +32 u64 a[12] arguments
//
// An argument that names a buffer is an offset from the record start. The
// routine writes into the output area of the record itself.
//
// Every call goes through `checked`, which fills the callee-saved registers
// with known values and exits with status 3 if the routine changes any, or sp.
// Exit status: 0 done, 2 unknown op, 3 register contract broken, 4 input too big.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"

        .equ    SYS_READ, 63
        .equ    SYS_WRITE, 64
        .equ    SYS_EXIT, 94
        .equ    IN_MAX, 96 << 20
        .equ    OUT_OFF, 16
        .equ    OUT_LEN, 24
        .equ    A0, 32
        .equ    A1, 40
        .equ    A2, 48
        .equ    A3, 56
        .equ    A4, 64
        .equ    A5, 72

// buf reg, field: reg = address of the buffer an argument names (x19 = record)
.macro  buf reg, field
        ldr     \reg, [x19, #\field]
        add     \reg, \reg, x19
.endm

.macro  op number, handler                      // one dispatch table entry
        .word   \number, \handler - ops
.endm

.macro  call routine
        adr     x16, \routine
        bl      checked
.endm

        .text
        .global _start
_start:
        adrl    x20, inbuf
        mov     x21, #0
1:      mov     x0, #0                          // read all of stdin
        add     x1, x20, x21
        mov     x2, #IN_MAX
        subs    x2, x2, x21
        b.eq    too_big
        mov     x8, #SYS_READ
        svc     #0
        cmp     x0, #0
        b.le    2f
        add     x21, x21, x0
        b       1b
2:      add     x21, x20, x21                   // end of input
        mov     x19, x20
next:   cmp     x19, x21
        b.hs    done
        ldr     x9, [x19]
        adr     x10, ops
5:      ldp     w11, w12, [x10], #8             // (op, handler - ops) pairs
        cbz     w11, bad_op
        cmp     x11, x9
        b.ne    5b
        adr     x10, ops
        add     x10, x10, w12, sxtw
        br      x10
after:  ldr     x2, [x19, #OUT_LEN]             // write the output area
        buf     x1, OUT_OFF
3:      cbz     x2, 4f
        mov     x0, #1
        mov     x8, #SYS_WRITE
        svc     #0
        cmp     x0, #0
        b.le    bad_op
        add     x1, x1, x0
        sub     x2, x2, x0
        b       3b
4:      ldr     x9, [x19, #8]
        add     x19, x19, x9
        b       next

done:   mov     x0, #0
        b       exit
bad_op: mov     x0, #2
        b       exit
too_big:
        mov     x0, #4
exit:   mov     x8, #SYS_EXIT
        svc     #0

// checked: call x16 with x0-x7, v0-v7 as set; verify x19-x28, d8-d15 and sp.
checked:
        stp     x29, x30, [sp, #-112]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x9, sp
        str     x9, [sp, #96]
        mov     x9, #0x5555555555555555
        .irp    r, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28
        add     x\r, x9, #\r
        .endr
        .irp    r, 8, 9, 10, 11, 12, 13, 14, 15
        add     x10, x9, #\r
        fmov    d\r, x10
        .endr
        blr     x16
        mov     x9, #0x5555555555555555
        .irp    r, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28
        add     x10, x9, #\r
        cmp     x10, x\r
        b.ne    broken
        .endr
        .irp    r, 8, 9, 10, 11, 12, 13, 14, 15
        add     x10, x9, #\r
        fmov    x11, d\r
        cmp     x10, x11
        b.ne    broken
        .endr
        mov     x10, sp
        ldr     x11, [sp, #96]
        cmp     x10, x11
        b.ne    broken
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #112
        ret
broken: mov     x0, #3
        b       exit

// ------------------------------------------------------------------ math ----
h_expf8:                                        // 8 floats: two expf4 calls
        buf     x9, A0
        buf     x22, OUT_OFF
        ldp     q0, q21, [x9]
        bl      expf4
        str     q0, [x22]
        mov     v0.16b, v21.16b
        bl      expf4
        str     q0, [x22, #16]
        b       after
h_expf1:
        ldr     s0, [x19, #A0]
        bl      expf1
        buf     x9, OUT_OFF
        str     s0, [x9]
        b       after
h_sincos64:
        ldr     d0, [x19, #A0]
        bl      sincos64
        buf     x9, OUT_OFF
        stp     d0, d1, [x9]
        b       after
h_log64:
        ldr     d0, [x19, #A0]
        bl      log64
        b       put_d0
h_exp64:
        ldr     d0, [x19, #A0]
        bl      exp64
put_d0: buf     x9, OUT_OFF
        str     d0, [x9]
        b       after
h_rope_init:
        buf     x0, OUT_OFF
        ldr     x1, [x19, #A0]
        ldr     s0, [x19, #A1]
        call    rope_init
        b       after
h_rope_cs:
        buf     x0, OUT_OFF
        buf     x1, A3
        buf     x2, A0
        ldr     x3, [x19, #A1]
        ldr     x4, [x19, #A2]
        call    rope_cs
        b       after
h_rope_apply:
        buf     x0, OUT_OFF
        buf     x1, A0
        buf     x2, A1
        ldr     x3, [x19, #A2]
        ldr     x4, [x19, #A3]
        call    rope_apply
        b       after
h_rmsnorm:
        buf     x0, OUT_OFF
        buf     x1, A0
        buf     x2, A1
        ldr     x3, [x19, #A2]
        ldr     s0, [x19, #A3]
        call    rmsnorm
        b       after
h_softmax:
        buf     x0, OUT_OFF
        ldr     x1, [x19, #A0]
        call    softmax
        b       after
h_silu_mul:
        buf     x0, OUT_OFF
        buf     x1, A0
        ldr     x2, [x19, #A1]
        call    silu_mul
        b       after
h_vec_add:
        buf     x0, OUT_OFF
        buf     x1, A0
        ldr     x2, [x19, #A1]
        call    vec_add
        b       after
h_argmax:
        buf     x0, A0
        ldr     x1, [x19, #A1]
        call    argmax
put_x0: buf     x9, OUT_OFF
        str     x0, [x9]
        b       after
h_sample:                                       // output: token, rng, probs
        buf     x0, A0
        buf     x1, OUT_OFF
        add     x3, x1, #8
        add     x1, x1, #16
        ldr     x2, [x19, #A1]
        ldr     s0, [x19, #A2]
        ldr     s1, [x19, #A3]
        call    sample_top_p
        b       put_x0

// ---------------------------------------------------------------- matmul ----
h_quant:                                        // output: g_xq [K], g_xs [K/32]
        buf     x0, A0
        mov     x1, #0
        mov     x2, #0
        ldr     x3, [x19, #A1]
        lsr     x3, x3, #5
        call    quant_x
        buf     x0, OUT_OFF
        adrl    x1, g_xq
        ldr     x2, [x19, #A1]
        bl      copy
        adrl    x1, g_xs
        ldr     x2, [x19, #A1]
        lsr     x2, x2, #3
        bl      copy
        b       after
h_dequant:                                      // a0: scale format, fp16 only
        buf     x0, A1
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A2]
        call    dequant_row
        b       after
h_matmul:                                       // a0: scale format, fp16 only
        buf     x0, A2
        mov     x1, #0
        mov     x2, #0
        ldr     x3, [x19, #A3]
        lsr     x3, x3, #5
        call    quant_x
        buf     x0, A1
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A3]
        ldr     x3, [x19, #A4]
        ldr     x4, [x19, #A5]
        mov     x5, #1
        mov     x6, #0
        call    matmul_range
        b       after
h_dot:
        buf     x0, A0
        buf     x1, A1
        ldr     x2, [x19, #A2]
        call    dot_f32
        buf     x9, OUT_OFF
        str     s0, [x9]
        b       after
h_saxpy:
        buf     x0, OUT_OFF
        buf     x1, A0
        ldr     x2, [x19, #A1]
        ldr     s0, [x19, #A2]
        call    saxpy_f32
        b       after

h_rq_convert:                                   // a0 W, a1 N, a2 K; out: dst [N K], S [N]
        buf     x0, A0
        buf     x1, OUT_OFF
        ldr     x3, [x19, #A1]
        ldr     x4, [x19, #A2]
        mul     x9, x3, x4
        add     x2, x1, x9
        call    rowq_convert
        b       after
h_rq_quant:                                     // a0 x, a1 K; out: a vector's own digits [2 K], scale
        mov     x22, #1
        str     x22, [sp, #-16]!                // one vector
        buf     x25, A0
        bl      rq_quant
        add     sp, sp, #16
        buf     x0, OUT_OFF
        adrl    x1, g_rqx1
        ldr     x2, [x19, #A1]
        lsl     x2, x2, #1
        bl      copy
        adrl    x1, g_rqs
        mov     x2, #4
        bl      copy
        b       after
// rq_quant: quantise [sp] vectors of a1 or a4 values at x25, as two threads would
rq_quant:
        mov     x24, x30
        ldr     x23, [sp]
        ldr     x22, [x19, #A4]
        cmp     x23, #1
        b.ne    1f
        ldr     x9, [x19, #0]
        cmp     x9, #31
        b.ne    1f
        ldr     x22, [x19, #A1]
1:      mov     x0, x25                         // x22 K, x23 n
        mov     x1, #0
        lsr     x2, x22, #5
        mov     x3, x23
        lsl     x4, x22, #2
        mov     x5, #0
        call    rowq_max
        mov     x0, x25
        lsr     x1, x22, #5
        lsr     x2, x22, #4
        mov     x3, x23
        lsl     x4, x22, #2
        mov     x5, #3
        call    rowq_max
        mov     x0, x23
        call    rowq_scales
        mov     x0, x25
        mov     x1, #0
        lsr     x2, x22, #5
        mov     x3, x23
        lsl     x4, x22, #2
        call    rowq_digits
        mov     x0, x25
        lsr     x1, x22, #5
        lsr     x2, x22, #4
        mov     x3, x23
        lsl     x4, x22, #2
        call    rowq_digits
        ret     x24
h_rq_matmul:                                    // a0 Wn, a1 S, a2 x [n][K], a3 N, a4 K, a5 n, a6 shares; out [n][N]
        ldr     x22, [x19, #A5]
        str     x22, [sp, #-16]!
        buf     x25, A2
        bl      rq_quant
        add     sp, sp, #16
        ldr     x22, [x19, #A5]
2:      tst     x22, #3
        b.eq    21f
        mov     x0, x22
        ldr     x1, [x19, #A4]
        bl      rowq_blank
        add     x22, x22, #1
        b       2b
21:     adrl    x9, g_rqp
        buf     x10, A1
        stp     x10, xzr, [x9]
        mov     x22, #0
3:      buf     x0, A0
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A4]
        ldr     x9, [x19, #A3]
        lsr     x9, x9, #3                      // eights of rows, in a6 shares
        ldr     x10, [x19, #80]
        mul     x3, x22, x9
        udiv    x3, x3, x10
        add     x4, x22, #1
        mul     x4, x4, x9
        udiv    x4, x4, x10
        ldr     x5, [x19, #A5]
        ldr     x6, [x19, #A3]
        lsl     x6, x6, #2
        mov     x7, #4
        ldr     x11, [x19, #88]                 // a7: by bank, in four shares
        cbz     x11, 31f
        mov     x3, #0
        mov     x4, x9
        mov     x7, x22
31:     call    rowq_range
        add     x22, x22, #1
        ldr     x9, [x19, #80]
        cmp     x22, x9
        b.lo    3b
        b       after

h_rq_fin:                                       // a0 C [2 n][N], a1 S, a2 x [n][K], a3 N, a4 K, a5 n, a6 add; out [n][N], as given
        ldr     x22, [x19, #A5]
        str     x22, [sp, #-16]!
        buf     x25, A2
        bl      rq_quant                        // for the vectors' scales
        add     sp, sp, #16
        adrl    x9, g_rqp
        buf     x10, A1
        ldr     x11, [x19, #80]
        stp     x10, x11, [x9]
        mov     x22, #0
1:      buf     x0, A0                          // the fours of rows, in two shares
        buf     x1, OUT_OFF
        ldr     x9, [x19, #A3]
        lsl     x2, x9, #2
        lsr     x9, x9, #2
        mul     x3, x22, x9
        lsr     x3, x3, #1
        add     x4, x22, #1
        mul     x4, x4, x9
        lsr     x4, x4, #1
        ldr     x5, [x19, #A5]
        mov     x6, x2
        call    rowq_fin
        add     x22, x22, #1
        cmp     x22, #2
        b.lo    1b
        b       after
h_rq_row:                                       // a0 a filed row, a1 K; out: the row [K], its scale
        buf     x0, A0
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A1]
        call    rowq_row
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A1]
        str     s0, [x1, x2]
        b       after

h_head2:                                        // a0 E, a1 gain, a2 x, a3 N, a4 K, a5 shares; out [N], lower limit, rows redone
        buf     x0, A0
        buf     x1, A1
        ldr     x2, [x19, #A3]
        ldr     x3, [x19, #A4]
        adrl    x4, h2mem
        call    head2_init
        mov     x0, #0                          // the coarse copy in two shares
        ldr     x1, [x19, #A3]
        lsr     x1, x1, #3
        mov     x2, #0
        call    head2_rows
        ldr     x0, [x19, #A3]
        lsr     x1, x0, #2
        lsr     x0, x0, #3
        mov     x2, #1
        call    head2_rows
        buf     x0, A2                          // quantised as for the kernel,
        mov     x1, #0
        mov     x2, #0
        ldr     x3, [x19, #A4]
        lsr     x3, x3, #5
        call    quant_x
        call    head2_prep                      // and from that to 15 bits
        mov     x22, #0
1:      buf     x0, OUT_OFF
        ldr     x9, [x19, #A3]
        lsr     x9, x9, #2                      // fours of rows, in a5 shares
        ldr     x10, [x19, #A5]
        mul     x1, x22, x9
        udiv    x1, x1, x10
        add     x2, x22, #1
        mul     x2, x2, x9
        udiv    x2, x2, x10
        mov     x3, x22
        call    head2_range
        add     x22, x22, #1
        ldr     x9, [x19, #A5]
        cmp     x22, x9
        b.lo    1b
        buf     x0, OUT_OFF
        call    head2_scan
        mov     x22, x0
        buf     x0, A0                          // the listed rows, in two shares
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A4]
        adrl    x9, g_h2
        ldr     x3, [x9, #24]
        mov     x4, #0
        lsr     x5, x22, #1
        call    matmul_list
        buf     x0, A0
        buf     x1, OUT_OFF
        ldr     x2, [x19, #A4]
        adrl    x9, g_h2
        ldr     x3, [x9, #24]
        lsr     x4, x22, #1
        mov     x5, x22
        call    matmul_list
        buf     x9, OUT_OFF
        ldr     x10, [x19, #A3]
        add     x9, x9, x10, lsl #2
        str     w22, [x9, #4]
        adrl    x10, g_h2l
        ldr     s0, [x10]
        mov     x11, #1
3:      ldr     s1, [x10, #64]!
        fmaxnm  s0, s0, s1
        add     x11, x11, #1
        cmp     x11, #8
        b.lo    3b
        str     s0, [x9]
        b       after

copy:   cbz     x2, 2f                          // x0 = dst (advanced), x1 = src, x2 = bytes
1:      ldrb    w9, [x1], #1
        strb    w9, [x0], #1
        subs    x2, x2, #1
        b.ne    1b
2:      ret

        .balign 8
ops:
        op      1, h_expf8
        op      2, h_expf1
        op      3, h_sincos64
        op      5, h_log64
        op      6, h_exp64
        op      7, h_rope_init
        op      8, h_rope_cs
        op      9, h_rope_apply
        op      10, h_rmsnorm
        op      11, h_softmax
        op      12, h_silu_mul
        op      13, h_vec_add
        op      14, h_argmax
        op      15, h_sample
        op      17, h_quant
        op      18, h_dequant
        op      19, h_matmul
        op      20, h_dot
        op      21, h_saxpy
        op      30, h_rq_convert
        op      31, h_rq_quant
        op      32, h_rq_matmul
        op      33, h_rq_fin
        op      34, h_rq_row
        op      40, h_head2
        .word   0, 0

        .bss
        .balign 64
inbuf:  .space  IN_MAX
h2mem:  .space  32 << 20                        // head2_init's memory
