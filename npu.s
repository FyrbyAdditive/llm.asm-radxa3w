// ============================================================================
// npu.s -- LAB: the RK3566's NPU takes the first rows of a row-scaled matmul.
//
//   void npu_init(void)            power it, and keep every layer's four
//                                  matrices a third time, in its layout
//   void npu_plan(u64 N, u64 K, u64 n)   before the vectors are quantised:
//                                  how many rows it takes of this matmul,
//                                  and where the digits go for it
//   u64  npu_go(void)              start it; returns the rows it takes, the
//                                  matrix's first, a multiple of 16, or 0
//   u64  npu_wait(void)            until it is done; 1 if it never was: it is
//                                  then reset and left alone for good
//   void npu_fin(float *out, u64 q0, u64 q1, u64 n, u64 stride)
//                                  a thread's part of its sums, rows 4 q0 up
//                                  to 4 q1, into out (engine/rowq.s)
//   void npu_stats(void)           print and clear the counts
//   t_npu                          the share of the rows it starts with, in
//                                  64ths
//
// The NPU multiplies int8 by int8 into int32, M vectors of K by N rows of K.
// A vector's two digits (engine/rowq.s) are two vectors to it, so its two
// sums of a row are the two the cores' kernel adds up, and the result is the
// same number whoever computes the row.
//
// It reads and writes memory itself, below 4 GiB and past the cores' caches:
// what the cores write for it is cleaned out of the caches to memory before
// it starts, and what it writes is dropped from the caches before it is read.
// Its buffers are at fixed addresses in the low bank, which nothing else
// uses: the arena is the high bank.
//
//   weights  [N/16][K/32][16 rows][32 columns], a byte each
//   vectors  [2 n][K]: vector v's high digits, then its low
//   sums     [2 n][N] int32
//
// A task is a list of register values, Rockchip's for a matmul as their
// library submitted it (tests/logs/2026-12-07-linux-npu.log), with the
// entries that depend on the shape set here as measured on 8 Dec 2026
// (docs/RADXA3W.md).
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"
        .include "engine/constants.inc"

        .ifdef  BOARD_RADXA3W

        .equ    NPU, 0xfde40000
        .equ    PMU, 0xfdd90000
        .equ    CRU, 0xfdd20000
        .equ    NPU_LIST, 0x3f000000
        .equ    NPU_A, 0x3f100000               // 2 BATCH vectors of up to 4096
        .equ    NPU_C, 0x3f200000               // 2 BATCH lines of up to 8192 sums
        .equ    NPU_W, 0x40000000               // the weights, 420 MB of them
        .equ    LIST_BYTES, 121 * 8
        .ifndef NPU_SHARE
        .equ    NPU_SHARE, 44
        .endif
        .equ    NPU_TRIES, 0x200000             // looks at its status before giving up: about 0.1 s

        .equ    G_DEAD, 0                       // not to be used
        .equ    G_ROWS, 8                       // rows of the matmul in hand
        .equ    G_K, 16
        .equ    G_TASKS, 24                     // counts since npu_stats
        .equ    G_LOST, 32
        .equ    G_WAIT, 40                      // ns waited for it after the cores were done
        .equ    G_LATE, 48                      // tasks not yet done when the cores were
        .equ    G_CMP, 56                       // NPU_CHECK: results compared with the cores', and how many differ
        .equ    G_BAD, 64
        .equ    NPU_T, 0x3f400000               // NPU_CHECK: its results apart
        .equ    G_SHARE, 240                    // where the share of the matmul in hand is kept
        .equ    G_T0, 72                        // the last mark, and the time between marks:
        .equ    G_TQ, 80                        // quantising, the cores' rows, waiting, its sums

        .text

// put i, w: the list's entry i takes the value w\w.
.macro  put i, w
        str     w\w, [x10, #8 * \i]
.endm

// ----------------------------------------------------------------------------
// void npu_plan(u64 N, u64 K, u64 n)
// ----------------------------------------------------------------------------
fn npu_plan
        adrl    x9, g_npu
        adrl    x11, g_rqa
        stp     xzr, xzr, [x11]
        str     xzr, [x9, #G_ROWS]
        ldr     x10, [x9, #G_DEAD]
        cbnz    x10, 9f
        adrl    x14, g_rqtab                    // which matmul: the one just counted
        ldr     x14, [x14, #8]
        sub     x14, x14, #1
        and     x10, x14, #3                    // its share: by the matrix's kind and
        add     x10, x2, x10, lsl #6            // the number of vectors
        adrl    x13, g_npus
        add     x10, x13, x10
        str     x10, [x9, #G_SHARE]
        ldrb    w10, [x10]
        lsr     x12, x0, #6
        mul     x12, x12, x10                   // its rows
        and     x12, x12, #~15
        cbz     x12, 9f
        stp     x12, x1, [x9, #G_ROWS]
        mov     x13, #NPU_A
        stp     x13, x1, [x11]
        adrl    x15, g_npuw
        ldr     x15, [x15, x14, lsl #3]         // its weights

        lsl     x2, x2, #1                      // M
        mov     x10, #NPU_LIST
        add     x10, x10, #2
        mul     x3, x2, x1
        sub     x3, x3, #1
        lsr     x3, x3, #15                     // 32 KiB banks for the vectors,
        add     x3, x3, #1
        mov     w4, #8
        sub     w4, w4, w3
        orr     w4, w3, w4, lsl #4              // and the rest for the weights
        put     3, 4
        put     16, 4
        lsl     w4, w2, #4
        put     6, 4
        orr     w4, w2, #0x10000
        put     9, 4
        put     31, 4
        sub     w4, w1, #1
        orr     w4, w1, w4, lsl #16
        put     10, 4
        put     12, 2
        mul     w4, w1, w12
        put     13, 4
        put     14, 1
        put     32, 1
        orr     w4, w12, #0x01000000
        orr     w4, w4, #0x00010000
        put     15, 4
        lsr     w4, w1, #5
        orr     w4, w4, #0x10000
        put     17, 4
        put     26, 13
        lsr     w4, w1, #3
        put     29, 4
        put     35, 15
        sub     w4, w2, #1
        put     71, 4
        lsl     w4, w4, #16
        put     62, 4
        sub     w4, w12, #1
        put     63, 4
        orr     w4, w4, w4, lsl #16
        put     73, 4
        mov     w4, #NPU_C
        put     68, 4
        lsr     w4, w12, #1
        sub     w4, w4, #2
        orr     w4, w4, w4, lsl #16
        put     72, 4
        mov     x10, #NPU_LIST
        add     x11, x10, #LIST_BYTES
1:      dc      cvac, x10
        add     x10, x10, #64
        cmp     x10, x11
        b.lo    1b
        dsb     sy
9:      ret

// ----------------------------------------------------------------------------
// u64 npu_go(void)
// ----------------------------------------------------------------------------
fn npu_go
        adrl    x9, g_npu
        adrl    x10, g_rqa
        stp     xzr, xzr, [x10]
        ldr     x0, [x9, #G_ROWS]
        cbz     x0, 9f
        dsb     sy                              // the digits are in memory
        mov     x10, #NPU
        mov     w11, #NPU_LIST
        str     w11, [x10, #0x10]
        mov     w11, #116                       // the list's entries, less one
        str     w11, [x10, #0x14]
        mov     w11, #0x300
        str     w11, [x10, #0x20]
        str     w11, [x10, #0x24]
        mov     w11, #0x7001                    // one task
        str     w11, [x10, #0x30]
        str     wzr, [x10, #0x34]
        mov     w11, #1
        str     w11, [x10, #0x08]
        str     wzr, [x10, #0x08]
        ldr     x11, [x9, #G_TASKS]
        add     x11, x11, #1
        str     x11, [x9, #G_TASKS]
9:      ret

// ----------------------------------------------------------------------------
// u64 npu_wait(void)
// ----------------------------------------------------------------------------
fn npu_wait
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, #NPU
        adrl    x9, g_npu
        ldr     x11, [x9, #G_SHARE]
        ldrb    w12, [x11]
        ldr     w10, [x19, #0x2c]
        tst     w10, #0x300
        b.eq    0f
        cmp     w12, #64                        // done before the cores were: a
        cinc    w12, w12, lo                    // 64th more of the rows next time
        strb    w12, [x11]
        b       3f
0:      cmp     w12, #4                         // not yet: a 64th fewer
        sub     w10, w12, #1
        csel    w12, w10, w12, hi
        strb    w12, [x11]
        ldr     x10, [x9, #G_LATE]
        add     x10, x10, #1
        str     x10, [x9, #G_LATE]
        bl      timer_ns
        mov     x20, x0
        mov     x10, #NPU_TRIES
1:      ldr     w9, [x19, #0x2c]
        tst     w9, #0x300
        b.ne    2f
        subs    x10, x10, #1
        b.ne    1b
        mov     w9, #0x1ffff                    // it never ends: reset it, and
        str     w9, [x19, #0x24]                // the cores take its rows from
        mov     x10, #CRU                       // now on
        mov     w9, #0x18001800
        str     w9, [x10, #0x408]
        mov     w9, #0x18000000
        str     w9, [x10, #0x408]
        adrl    x9, g_npu
        mov     x10, #1
        str     x10, [x9, #G_DEAD]
        ldr     x10, [x9, #G_LOST]
        add     x10, x10, #1
        str     x10, [x9, #G_LOST]
        mov     x0, #1
        b       9f
2:      bl      timer_ns
        sub     x0, x0, x20
        adrl    x9, g_npu
        ldr     x10, [x9, #G_WAIT]
        add     x10, x10, x0
        str     x10, [x9, #G_WAIT]
3:      mov     w9, #0x1ffff
        str     w9, [x19, #0x24]
        mov     x0, #0
9:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// ----------------------------------------------------------------------------
// void npu_mark(u64 i)
// The time since the last mark is added to count i of ten; -1: only mark.
// ----------------------------------------------------------------------------
fn npu_mark
        mov     x14, x30
        mov     x15, x0
        bl      timer_ns
        adrl    x9, g_npu
        ldr     x10, [x9, #G_T0]
        str     x0, [x9, #G_T0]
        tbnz    x15, #63, 1f
        sub     x0, x0, x10
        add     x9, x9, x15, lsl #3
        ldr     x10, [x9, #G_TQ]
        add     x10, x10, x0
        str     x10, [x9, #G_TQ]
1:      ret     x14

// ----------------------------------------------------------------------------
// void npu_fin(float *out, u64 q0, u64 q1, u64 n, u64 stride)
// The lines' parts for these rows are dropped from the caches, then read.
// ----------------------------------------------------------------------------
fn npu_fin
        adrl    x9, g_npu
        ldr     x10, [x9, #G_ROWS]
        lsl     x10, x10, #2                    // bytes from a line of sums to the next
        mov     x11, #NPU_C
        add     x12, x11, x1, lsl #4
        add     x13, x11, x2, lsl #4
        lsl     x14, x3, #1
1:      bic     x15, x12, #63
2:      dc      civac, x15
        add     x15, x15, #64
        cmp     x15, x13
        b.lo    2b
        add     x12, x12, x10
        add     x13, x13, x10
        subs    x14, x14, #1
        b.ne    1b
        dsb     sy
        mov     x6, x4
        mov     x5, x3
        mov     x4, x2
        mov     x3, x1
        mov     x1, x0
        mov     x0, x11
        mov     x2, x10
        b       rowq_fin                        // (sums, out, line, q0, q1, n, stride)

// ----------------------------------------------------------------------------
// void npu_stats(void)
// ----------------------------------------------------------------------------
fn npu_stats
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x19, g_npu
        adr     x0, s_npu1
        bl      con_puts
        ldr     x0, [x19, #G_TASKS]
        bl      put_u64
        adr     x0, s_npu2
        bl      con_puts
        ldr     x0, [x19, #G_LATE]
        bl      put_u64
        adr     x0, s_npu3
        bl      con_puts
        ldr     x0, [x19, #G_WAIT]
        bl      put_u64
        adr     x0, s_npu4
        bl      con_puts
        ldr     x0, [x19, #G_LOST]
        bl      put_u64
        adr     x0, s_npu7
        bl      con_puts
        mov     x20, #0
1:      add     x9, x19, x20, lsl #3
        ldr     x0, [x9, #G_TQ]
        str     xzr, [x9, #G_TQ]
        mov     x9, #1000
        udiv    x0, x0, x9
        bl      put_u64
        mov     w0, #' '
        bl      con_putc
        add     x20, x20, #1
        cmp     x20, #10
        b.lo    1b
        .ifdef  NPU_CHECK
        adr     x0, s_npu5
        bl      con_puts
        ldr     x0, [x19, #G_CMP]
        bl      put_u64
        adr     x0, s_npu6
        bl      con_puts
        ldr     x0, [x19, #G_BAD]
        bl      put_u64
        stp     xzr, xzr, [x19, #G_CMP]
        .endif
        mov     w0, #'\n'
        bl      con_putc
        stp     xzr, xzr, [x19, #G_TASKS]
        stp     xzr, xzr, [x19, #G_WAIT]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// ----------------------------------------------------------------------------
// void npu_init(void)
// x19 g_ctx, x20 the table's next entry, x21 layer, x22 the matrix in the
// file, x23 N, x24 K, x25 which of the four, x26 its copy, x27 row, x28 the
// next copy.
// ----------------------------------------------------------------------------
fn npu_init
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        adrl    x19, g_npu
        mov     x9, #1
        str     x9, [x19, #G_DEAD]              // until it is seen to be there
        mov     x10, #PMU
        mov     w9, #0x00020000                 // its power domain on,
        str     w9, [x10, #0xa0]
        mov     x11, #0x100000
1:      ldr     w9, [x10, #0x98]
        tbz     w9, #1, 2f
        subs    x11, x11, #1
        b.ne    1b
        b       9f
2:      mov     w9, #0x00040000                 // and its bus out of idle
        str     w9, [x10, #0x50]
        mov     x11, #0x100000
3:      ldr     w9, [x10, #0x68]
        tbz     w9, #2, 4f
        subs    x11, x11, #1
        b.ne    3b
        b       9f
4:      mov     x10, #CRU                       // a reset, whatever was there
        mov     w9, #0x18001800
        str     w9, [x10, #0x408]
        mov     w9, #0x18000000
        str     w9, [x10, #0x408]

        adr     x9, t_npu                       // every share as it starts
        ldrb    w9, [x9]
        adrl    x10, g_npus
        mov     x11, #256
45:     strb    w9, [x10], #1
        subs    x11, x11, #1
        b.ne    45b
        adr     x9, t_list                      // the list as it is for any shape
        mov     x10, #NPU_LIST
        mov     x11, #LIST_BYTES / 8
5:      ldr     x12, [x9], #8
        str     x12, [x10], #8
        subs    x11, x11, #1
        b.ne    5b

        adrl    x19, g_ctx
        adrl    x20, g_npuw
        mov     x28, #NPU_W
        mov     x21, #0
10:     ldr     x9, [x19, #CTX_N_LAYERS]
        cmp     x21, x9
        b.hs    8f
        ldr     x9, [x19, #CTX_LAYER_STRIDE]
        ldr     x10, [x19, #CTX_LAYERS]
        madd    x22, x21, x9, x10
        ldr     x9, [x19, #CTX_DIM]
        ldr     x10, [x19, #CTX_HEAD_DIM]
        add     x22, x22, x9, lsl #3
        add     x22, x22, x10, lsl #3
        add     x22, x22, #63
        and     x22, x22, #~63
        mov     x25, #0
11:     ldr     x11, [x19, #CTX_DIM]
        ldp     x12, x13, [x19, #CTX_Q_DIM]
        ldr     x14, [x19, #CTX_HIDDEN]
        cmp     x25, #1
        b.eq    12f
        b.hi    13f
        add     x23, x12, x13, lsl #1           // q|k|v
        mov     x24, x11
        b       15f
12:     mov     x23, x11                        // o
        mov     x24, x12
        b       15f
13:     cmp     x25, #3
        b.eq    14f
        lsl     x23, x14, #1                    // gate|up
        mov     x24, x11
        b       15f
14:     mov     x23, x11                        // down
        mov     x24, x14
15:     mov     x26, x28
        str     x26, [x20], #8
        mov     x27, #0
16:     mov     x0, x22                         // a row at its row scale,
        adrl    x1, g_npurow
        mov     x2, x24
        bl      rowq_row
        lsr     x9, x27, #4                     // and its 32-byte blocks to their
        mul     x9, x9, x24                     // places in its sixteen's
        add     x9, x26, x9, lsl #4
        and     x10, x27, #15
        add     x9, x9, x10, lsl #5
        adrl    x10, g_npurow
        lsr     x11, x24, #5
17:     ldp     q0, q1, [x10], #32
        stp     q0, q1, [x9]
        add     x9, x9, #512
        subs    x11, x11, #1
        b.ne    17b
        add     x22, x22, x24
        add     x22, x22, x24, lsr #4
        add     x27, x27, #1
        cmp     x27, x23
        b.lo    16b
        madd    x28, x23, x24, x26
18:     dc      cvac, x26                       // to memory
        add     x26, x26, #64
        cmp     x26, x28
        b.lo    18b
        add     x22, x22, #63
        and     x22, x22, #~63
        add     x25, x25, #1
        cmp     x25, #4
        b.lo    11b
        add     x21, x21, #1
        b       10b
8:      dsb     sy
        adrl    x19, g_npu
        str     xzr, [x19, #G_DEAD]
9:      ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

        .ifdef  NPU_CHECK
// void npu_check0(const float *out, u64 rows, u64 n, u64 stride)
// NPU_CHECK: the cores compute every row, and the NPU's results go to a place
// of their own, which starts as what is in out now (for a matmul that adds).
fn npu_check0
        cbz     x1, 9f
        mov     x9, #NPU_T
1:      mov     x10, x0
        mov     x11, x1
2:      ldr     w12, [x10], #4
        str     w12, [x9], #4
        subs    x11, x11, #1
        b.ne    2b
        add     x0, x0, x3
        subs    x2, x2, #1
        b.ne    1b
9:      ret

// void npu_check1(const float *out, u64 rows, u64 n, u64 stride)
// Count the results that are not the cores', bit for bit.
fn npu_check1
        adrl    x13, g_npu
        ldp     x14, x15, [x13, #G_CMP]
        mov     x9, #NPU_T
1:      mov     x10, x0
        mov     x11, x1
2:      ldr     w12, [x10], #4
        ldr     w16, [x9], #4
        cmp     w12, w16
        cinc    x15, x15, ne
        add     x14, x14, #1
        subs    x11, x11, #1
        b.ne    2b
        add     x0, x0, x3
        subs    x2, x2, #1
        b.ne    1b
        stp     x14, x15, [x13, #G_CMP]
        ret
        .endif

s_npu1: .asciz  "[npu] tasks "
s_npu5: .asciz  ", compared "
s_npu7: .asciz  ", us quantising, cores, waiting, sums; embed, norm, qk, attention, norm, silu: "
s_npu6: .asciz  ", differ "
s_npu2: .asciz  ", late "
s_npu3: .asciz  ", waited ns "
s_npu4: .asciz  ", lost "

// t_npu: of every 64 rows of a matrix, how many are the NPU's to begin with.
// Each kind of matrix then finds its own for each number of vectors: one
// more after a matmul the NPU ended first, one fewer after one the cores did.
        .balign 4
        .global t_npu
t_npu:  .byte   NPU_SHARE

// t_list: Rockchip's list for a matmul, the shape's entries blank.
        .balign 8
t_list:
        .include "npu-list.inc"

        .bss
        .balign 64
g_npu:  .space  256
g_npuw: .space  8 * 4 * 64                      // [layer][4] the weights' copies
g_npus: .space  256                             // [kind of matrix][vectors] its share, in 64ths
g_npurow:
        .space  4096 + 64                       // a row on its way

        .endif
