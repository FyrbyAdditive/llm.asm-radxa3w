// ============================================================================
// engine/head2.s -- the output layer in two stages, for a greedy pick.
//
// A decoded token's logits are the largest matmul of all, 148 MiB of weights
// read from memory, and a greedy pick wants only their maximum. So the output
// layer is kept a second time, coarse: each row at one scale, the largest of
// its blocks' scales, with its weights rounded again to that; H2_COLS columns
// of it as they are, those with the largest final-norm gains, and every other
// weight as a 4-bit code for one of sixteen levels times a scale of the row's
// own. A row is then (K + H2_COLS) / 2 bytes, not K + K / 16.
//
// The first pass computes every row's logit from the coarse copy and a 15-bit
// copy of the activations the kernel will use, with a limit on how far that is
// from the logit engine/matmul.s would give. It writes the upper limit in
// place of the logit and keeps the largest lower limit. Then the rows whose
// upper limit reaches that are listed, a thousand or two of 151,936 in most
// steps, and matmul_list gives each its logit by the kernel's arithmetic: the
// same float. Every other row is left a number below the largest logit, so
// the largest of the array, and the first of equals, is the one the whole
// matmul would give.
//
// The activations. xh is the vector as quant_x left it, values times block
// scales. Its 15-bit copy has one scale, sx = largest |xh| / 16256, and two
// int8 digits a value: X = 128 h + l, |X| <= 16256, h in [-127, 127], l in
// [-64, 63]. A coarse row's result is one integer, 128 (c . h) + (c . l).
//
// The limit. With W a row as filed over its row scale S, C its coarse copy:
//   W.xh - sx C.X  =  W.(xh - sx X)  +  sx (W - C).X
//   |W.(xh - sx X)| <= |W| sx 0.51 sqrt(K)        (X is xh / sx rounded)
//   |(W - C).X| <= |W - C|coded |X|coded + |W - C|kept |X|kept
// and to that is added 2^-16 (|W| + |W - C|coded) sx |X|, far above what the
// float operations on either side can lose (some 2^-19 |W| sx |X| at worst).
//
// The layout is the Cortex-A55's (engine/matmul.s): sixteen bytes of the copy
// are loaded once, four columns of four rows or their codes, and `sdot` by
// element multiplies each row's four by the same four digits.
//
//   u64  head2_size(u64 N, u64 K)        bytes of memory head2_init needs
//   void head2_init(const void *E, const float *gain, u64 N, u64 K, void *mem)
//                      E: the output layer as filed, N rows of K
//   void head2_rows(u64 q0, u64 q1, u64 thread)
//                      then: the coarse copy of fours of rows q0 up to q1
//   void head2_prep(void)                after quant_x: the vector's part
//   void head2_range(float *out, u64 q0, u64 q1, u64 thread)
//                      the first pass for fours of rows q0 up to q1
//   u64  head2_scan(const float *out)    the rows to redo, listed; how many
//   g_h2               u64 N, K, E, the list: for the pool
// N is a multiple of 4, K of 32 with H2_COLS < K <= H2_MAXK.
//
// The coarse copy, four rows together (2 K + 2 H2_COLS bytes, whole lines):
//   (K - H2_COLS) / 8 units of 16 bytes: byte 4 row + c holds two codes, the
//       low for column 8 unit + c and the high for column 8 unit + 4 + c
//   H2_COLS / 4 units of 16 bytes: byte 4 row + c is the weight of column
//       K - H2_COLS + 4 unit + c
// in the order of columns that puts the H2_COLS kept ones last. Apart, 80
// bytes for the four rows: scale of the codes times S; S; and S times
// |W - C|coded, |W - C|kept and |W| + |W - C|coded.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .equ    H2_COLS, 64
        .equ    H2_MAXK, 4096
        .equ    H2_PF, 1024                     // the first pass asks for its weights this far ahead

// g_h2
        .equ    H2_N, 0
        .equ    H2_K, 8
        .equ    H2_E, 16                        // the output layer as filed
        .equ    H2_CAND, 24                     // rows to redo
        .equ    H2_P, 32                        // the coarse copy
        .equ    H2_M, 40                        // its 80 bytes a four
        .equ    H2_PERM, 48                     // u16 [K]: the columns in the coarse order
        .equ    H2_KAPPA, 64                    // f32 [4]: sx, and sx times the vector's three factors

// h2turn: two units of codes, 32 bytes. v8 and v9 take the bytes in turn,
// v10, v11 and v12, v13 their low and high codes' levels, v0, v1 and v2, v3
// the digits of each unit's eight columns. What is loaded
// is loaded ahead of its use, and nothing waits for the instruction before it:
// 18 cycles if the core does as measured.
.macro  h2turn pf
        and     v12.16b, v9.16b, v15.16b
        ldr     d8, [x10], #16
        ushr    v13.16b, v9.16b, #4
        ldr     d2, [x9, #16]
        sdot    v16.4s, v10.16b, v0.4b[0]
        ldr     d3, [x9, #24]
        ld1     {v8.d}[1], [x11], x0
        .if     \pf
        prfm    pldl1keep, [x10, x13]
        .endif
        tbl     v12.16b, {v14.16b}, v12.16b
        sdot    v17.4s, v10.16b, v1.4b[0]
        tbl     v13.16b, {v14.16b}, v13.16b
        sdot    v18.4s, v11.16b, v0.4b[1]
        sdot    v19.4s, v11.16b, v1.4b[1]
        and     v10.16b, v8.16b, v15.16b
        ldr     d9, [x10], #16
        ushr    v11.16b, v8.16b, #4
        ldr     d0, [x9, #32]
        sdot    v20.4s, v12.16b, v2.4b[0]
        ldr     d1, [x9, #40]
        ld1     {v9.d}[1], [x11], x0
        add     x9, x9, #32
        tbl     v10.16b, {v14.16b}, v10.16b
        sdot    v21.4s, v12.16b, v3.4b[0]
        tbl     v11.16b, {v14.16b}, v11.16b
        sdot    v22.4s, v13.16b, v2.4b[1]
        sdot    v23.4s, v13.16b, v3.4b[1]
.endm

// pad d: d\d times 1 + 2^-20, over any rounding on the way to a float. Uses x9, d7.
.macro  pad d
        mov     x9, #0x3ff0000000000000
        movk    x9, #0x1, lsl #32
        fmov    d7, x9
        fmul    d\d, d\d, d7
.endm

// cv r: the sixteen int8 of v\r times v2, rounded. Uses v5-v7, v16.
.macro  cv r
        sxtl    v5.8h, v\r\().8b
        sxtl2   v6.8h, v\r\().16b
        sxtl    v7.4s, v5.4h
        sxtl2   v5.4s, v5.8h
        sxtl    v16.4s, v6.4h
        sxtl2   v6.4s, v6.8h
        scvtf   v7.4s, v7.4s
        fmul    v7.4s, v7.4s, v2.4s
        fcvtns  v7.4s, v7.4s
        scvtf   v5.4s, v5.4s
        fmul    v5.4s, v5.4s, v2.4s
        fcvtns  v5.4s, v5.4s
        scvtf   v16.4s, v16.4s
        fmul    v16.4s, v16.4s, v2.4s
        fcvtns  v16.4s, v16.4s
        scvtf   v6.4s, v6.4s
        fmul    v6.4s, v6.4s, v2.4s
        fcvtns  v6.4s, v6.4s
        xtn     v7.4h, v7.4s
        xtn2    v7.8h, v5.4s
        xtn     v16.4h, v16.4s
        xtn2    v16.8h, v6.4s
        xtn     v\r\().8b, v7.8h
        xtn2    v\r\().16b, v16.8h
.endm

        .text

// h2row: the filed row x0, x2 long, at its row scale, the largest of its
// blocks', and rounded, to x1. s0 = the scale.
h2row:
        lsr     x6, x2, #5
        add     x10, x0, x2
        movi    v0.2d, #0
        mov     x12, x6
1:      ldr     h1, [x10], #2
        fcvt    s1, h1
        fmaxnm  s0, s0, s1
        subs    x12, x12, #1
        b.ne    1b
        add     x10, x0, x2
2:      ldr     h1, [x10], #2
        fcvt    s1, h1
        movi    v2.2d, #0
        fcmp    s0, #0.0
        b.eq    3f
        fdiv    s2, s1, s0
3:      dup     v2.4s, v2.s[0]
        ldp     q3, q4, [x0], #32
        cv      3
        cv      4
        stp     q3, q4, [x1], #32
        subs    x6, x6, #1
        b.ne    2b
        ret

// ----------------------------------------------------------------------------
// u64 head2_size(u64 N, u64 K)
// ----------------------------------------------------------------------------
fn head2_size
        mul     x9, x0, x1
        lsr     x9, x9, #1                      // half the weights
        mov     x10, #H2_COLS / 2 + 20 + 4
        madd    x9, x0, x10, x9
        add     x0, x9, x1, lsl #1
        add     x0, x0, #512
        ret

// ----------------------------------------------------------------------------
// void head2_init(const void *E, const float *gain, u64 N, u64 K, void *mem)
// The memory shared out and the order of the columns; head2_rows does the
// rest. x20 gain, x21 N, x22 K, x23 g_h2, x24 marks, x25 the column order.
// ----------------------------------------------------------------------------
fn head2_init
        stp     x20, x21, [sp, #-48]!
        stp     x22, x23, [sp, #16]
        stp     x24, x25, [sp, #32]
        mov     x20, x1
        mov     x21, x2
        mov     x22, x3
        adrl    x23, g_h2
        stp     x21, x22, [x23, #H2_N]
        str     x0, [x23, #H2_E]
        lsr     x9, x21, #2                     // the memory, shared out
        lsl     x10, x22, #1
        add     x10, x10, #2 * H2_COLS
        add     x4, x4, #63
        and     x4, x4, #~63
        str     x4, [x23, #H2_P]
        madd    x4, x9, x10, x4
        add     x4, x4, #64
        str     x4, [x23, #H2_M]
        mov     x10, #80
        madd    x4, x9, x10, x4
        add     x4, x4, #64
        str     x4, [x23, #H2_CAND]
        add     x4, x4, x21, lsl #2
        str     x4, [x23, #H2_PERM]

        adrl    x24, g_h2s                      // mark the H2_COLS largest gains
        mov     x9, #0
1:      strb    wzr, [x24, x9]
        add     x9, x9, #1
        cmp     x9, x22
        b.lo    1b
        mov     x10, #H2_COLS
2:      mov     x9, #0
        mov     x11, #0
        fmov    s0, #-1.0
3:      ldrb    w12, [x24, x9]
        cbnz    w12, 4f
        ldr     s1, [x20, x9, lsl #2]
        fabs    s1, s1
        fcmp    s1, s0
        b.le    4f
        fmov    s0, s1
        mov     x11, x9
4:      add     x9, x9, #1
        cmp     x9, x22
        b.lo    3b
        mov     w12, #1
        strb    w12, [x24, x11]
        subs    x10, x10, #1
        b.ne    2b
        ldr     x25, [x23, #H2_PERM]            // the order: the others, then those
        mov     x10, #0
        mov     w13, #0
5:      mov     x9, #0
6:      ldrb    w12, [x24, x9]
        cmp     w12, w13
        b.ne    7f
        strh    w9, [x25, x10, lsl #1]
        add     x10, x10, #1
7:      add     x9, x9, #1
        cmp     x9, x22
        b.lo    6b
        add     w13, w13, #1
        cmp     w13, #2
        b.lo    5b
        ldp     x24, x25, [sp, #32]
        ldp     x22, x23, [sp, #16]
        ldp     x20, x21, [sp], #48
        ret

// ----------------------------------------------------------------------------
// void head2_rows(u64 q0, u64 q1, u64 thread)
// x19 the filed row, x21 the row to stop at, x22 K, x23 g_h2, x24 row, x25
// the column order, x26 the row's four in the coarse copy, x27 their 80 bytes,
// x28 the thread's own 8 KiB: the row at its row scale, rounded; at 4096 what
// each block is times; at 4608 the codes [256] and levels [16]. s8 the row
// scale, s11 the scale of the codes; sums of squares: d9 of W, d12 of W - C on
// the coded columns, d13 on the kept.
// ----------------------------------------------------------------------------
fn head2_rows
        cmp     x0, x1
        b.hs    26f
        stp     x29, x30, [sp, #-144]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        stp     d8, d9, [sp, #96]
        stp     d10, d11, [sp, #112]
        stp     d12, d13, [sp, #128]
        adrl    x23, g_h2
        ldr     x22, [x23, #H2_K]
        ldr     x19, [x23, #H2_E]
        ldr     x25, [x23, #H2_PERM]
        ldr     x26, [x23, #H2_P]
        ldr     x27, [x23, #H2_M]
        lsl     x24, x0, #2
        lsl     x21, x1, #2
        add     x9, x22, x22, lsr #4
        madd    x19, x24, x9, x19
        lsl     x9, x22, #1
        add     x9, x9, #2 * H2_COLS
        madd    x26, x0, x9, x26
        mov     x9, #80
        madd    x27, x0, x9, x27
        adrl    x28, g_h2s
        add     x28, x28, x2, lsl #13
10:     mov     x0, x19                         // the row at its row scale, rounded
        mov     x1, x28
        mov     x2, x22
        bl      h2row
        fmov    s8, s0
        add     x13, x28, #4096                 // and what each block is times, to
        add     x10, x19, x22                   // be at that scale unrounded
        lsr     x12, x22, #5
11:     ldr     h1, [x10], #2
        fcvt    s1, h1
        movi    v2.2d, #0
        fcmp    s8, #0.0
        b.eq    12f
        fdiv    s2, s1, s8
12:     str     s2, [x13], #4
        subs    x12, x12, #1
        b.ne    11b
        movi    v16.2d, #0                      // the codes' scale: for levels made
        mov     x9, x28                         // for weights of root mean square 40
        mov     x10, x22
13:     ldr     q1, [x9], #16
        sdot    v16.4s, v1.16b, v1.16b
        subs    x10, x10, #16
        b.ne    13b
        addv    s16, v16.4s
        fmov    w9, s16
        ucvtf   d1, x9
        ucvtf   d2, x22
        fdiv    d1, d1, d2
        fsqrt   d1, d1
        mov     x9, #40
        ucvtf   d2, x9
        fdiv    d1, d1, d2
        fcvt    s11, d1
        fcmp    s11, #0.0
        b.ne    14f
        fmov    s11, #1.0

14:     add     x12, x28, #4096                 // for each rounded weight its code,
        add     x12, x12, #512
        adr     x13, k_mid                      // and the sixteen levels at this scale
        mov     x9, #-128
        mov     x10, #0
15:     scvtf   s1, x9
16:     cmp     x10, #15
        b.hs    17f
        ldr     s2, [x13, x10, lsl #2]
        fmul    s2, s2, s11
        fcmp    s1, s2
        b.le    17f
        add     x10, x10, #1
        b       16b
17:     add     x15, x9, #128
        strb    w10, [x12, x15]
        add     x9, x9, #1
        cmp     x9, #128
        b.lt    15b
        adr     x14, k_level
        add     x3, x12, #256
        mov     x9, #0
18:     ldr     s2, [x14, x9, lsl #2]
        fmul    s2, s2, s11
        str     s2, [x3, x9, lsl #2]
        add     x9, x9, #1
        cmp     x9, #16
        b.lo    18b

        and     x15, x24, #3                    // the codes
        add     x16, x26, x15, lsl #2
        fmov    d9, xzr
        fmov    d12, xzr
        fmov    d13, xzr
        add     x13, x28, #4096
        sub     x17, x22, #H2_COLS
        lsr     x17, x17, #3
        mov     x0, x25
20:     mov     x10, #0
21:     mov     w2, #0
        mov     x5, #0
22:     add     x4, x10, x5, lsl #2             // column 8 unit + c, then + 4
        ldrh    w1, [x0, x4, lsl #1]
        ldrsb   w6, [x19, x1]                   // as filed, at the row scale
        scvtf   s1, w6
        lsr     x7, x1, #5
        ldr     s2, [x13, x7, lsl #2]
        fmul    s1, s1, s2
        ldrsb   x6, [x28, x1]                   // rounded: its code
        add     x6, x6, #128
        ldrb    w6, [x12, x6]
        ldr     s2, [x3, x6, lsl #2]
        lsl     x7, x5, #2
        lsl     w6, w6, w7
        orr     w2, w2, w6
        fcvt    d3, s1
        fmadd   d9, d3, d3, d9
        fsub    s1, s1, s2
        fcvt    d3, s1
        fmadd   d12, d3, d3, d12
        add     x5, x5, #1
        cmp     x5, #2
        b.lo    22b
        strb    w2, [x16, x10]
        add     x10, x10, #1
        cmp     x10, #4
        b.lo    21b
        add     x0, x0, #16
        add     x16, x16, #16
        subs    x17, x17, #1
        b.ne    20b
        mov     x17, #H2_COLS / 4               // the columns kept
23:     mov     x10, #0
24:     ldrh    w1, [x0, x10, lsl #1]
        ldrsb   w6, [x19, x1]
        scvtf   s1, w6
        lsr     x7, x1, #5
        ldr     s2, [x13, x7, lsl #2]
        fmul    s1, s1, s2
        ldrsb   w6, [x28, x1]
        strb    w6, [x16, x10]
        scvtf   s2, w6
        fcvt    d3, s1
        fmadd   d9, d3, d3, d9
        fsub    s1, s1, s2
        fcvt    d3, s1
        fmadd   d13, d3, d3, d13
        add     x10, x10, #1
        cmp     x10, #4
        b.lo    24b
        add     x0, x0, #8
        add     x16, x16, #16
        subs    x17, x17, #1
        b.ne    23b

        fcvt    d3, s8                          // the four's 80 bytes
        fsqrt   d1, d12
        fsqrt   d2, d13
        fsqrt   d4, d9
        fadd    d4, d4, d1
        fmul    d1, d1, d3
        fmul    d2, d2, d3
        fmul    d4, d4, d3
        pad     1
        pad     2
        pad     4
        fcvt    s1, d1
        fcvt    s2, d2
        fcvt    s4, d4
        fmul    s5, s11, s8
        and     x9, x24, #3
        add     x10, x27, x9, lsl #2
        str     s5, [x10]
        str     s8, [x10, #16]
        str     s1, [x10, #32]
        str     s2, [x10, #48]
        str     s4, [x10, #64]

        add     x9, x22, x22, lsr #4
        add     x19, x19, x9
        add     x24, x24, #1
        tst     x24, #3
        b.ne    25f
        lsl     x9, x22, #1
        add     x9, x9, #2 * H2_COLS
        add     x26, x26, x9
        add     x27, x27, #80
25:     cmp     x24, x21
        b.lo    10b
        ldp     d12, d13, [sp, #128]
        ldp     d10, d11, [sp, #112]
        ldp     d8, d9, [sp, #96]
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #144
26:     ret

// ----------------------------------------------------------------------------
// void head2_prep(void)
// The vector quant_x has just quantised, to 15 bits: its scale, its digits in
// the coarse order, its part of the limits; and no lower limit yet. A zero
// vector's values times an infinite 1 / sx convert to 0.
// ----------------------------------------------------------------------------
fn head2_prep
        stp     x29, x30, [sp, #-16]!
        adrl    x9, g_h2
        adrl    x0, g_h2f
        ldr     x1, [x9, #H2_K]
        bl      dequant_x
        adrl    x9, g_h2
        ldr     x10, [x9, #H2_PERM]
        ldr     x11, [x9, #H2_K]
        adrl    x12, g_h2f
        movi    v0.2d, #0
        mov     x14, #0
1:      ldr     s1, [x12, x14, lsl #2]          // the largest |xh|
        fabs    s1, s1
        fmaxnm  s0, s0, s1
        add     x14, x14, #1
        cmp     x14, x11
        b.lo    1b
        mov     w5, #16256
        mov     w6, #-16256
        scvtf   s1, w5
        fdiv    s3, s0, s1                      // sx
        fdiv    s4, s1, s0
        adrl    x13, g_h2d
        mov     x14, #0
        mov     x15, #0                         // sum of squares so far
        mov     x16, #0                         // and at the end of the coded columns
        sub     x17, x11, #H2_COLS
2:      cmp     x14, x17
        csel    x16, x15, x16, eq
        ldrh    w0, [x10, x14, lsl #1]
        ldr     s1, [x12, x0, lsl #2]
        fmul    s1, s1, s4
        fcvtns  w2, s1
        cmp     w2, w5
        csel    w2, w2, w5, lt
        cmp     w2, w6
        csel    w2, w2, w6, gt
        add     w3, w2, #64                     // X = 128 h + l
        asr     w3, w3, #7
        sub     w1, w2, w3, lsl #7
        lsr     x4, x14, #3
        and     x7, x14, #7
        add     x4, x13, x4, lsl #4
        add     x4, x4, x7
        strb    w3, [x4]
        strb    w1, [x4, #8]
        sxtw    x2, w2
        madd    x15, x2, x2, x15
        add     x14, x14, #1
        cmp     x14, x11
        b.lo    2b
        fcvt    d4, s3                          // sx
        ucvtf   d0, x16
        fsqrt   d0, d0                          // |X| coded
        sub     x0, x15, x16
        ucvtf   d1, x0
        fsqrt   d1, d1                          // |X| kept
        ucvtf   d2, x15
        fsqrt   d2, d2
        mov     x0, #0x3ef0000000000000         // 2^-16 |X|
        fmov    d5, x0
        fmul    d2, d2, d5
        ucvtf   d5, x11
        fsqrt   d5, d5
        ldr     d6, k_051
        fmadd   d2, d5, d6, d2                  // + 0.51 sqrt(K)
        fmul    d0, d0, d4
        fmul    d1, d1, d4
        fmul    d2, d2, d4
        pad     0
        pad     1
        pad     2
        fcvt    s0, d0
        fcvt    s1, d1
        fcvt    s2, d2
        adrl    x9, g_h2 + H2_KAPPA
        stp     s3, s0, [x9]
        stp     s1, s2, [x9, #8]
        adrl    x12, g_h2l
        mov     w0, #0xff800000                 // -infinity
        mov     x1, #0
3:      str     w0, [x12], #64
        add     x1, x1, #1
        cmp     x1, #8
        b.lo    3b
        ldp     x29, x30, [sp], #16
        ret

// ----------------------------------------------------------------------------
// void head2_range(float *out, u64 q0, u64 q1, u64 thread)
// The last turns of a four load the first two units of the next.
// x7 out, x10 and x11 the bytes (x11 eight on), x16 the 80 bytes, x9 digits,
// x2 fours left, x13 how far ahead is asked for, x12 turns, x14 a four's.
// v16-v23 the codes' sums, v24-v27 the kept columns', v28 the largest lower
// limit, v29 the scale and the vector's factors, v31 128, v14 the levels, v15
// the low four bits.
// ----------------------------------------------------------------------------
fn head2_range
        cmp     x1, x2
        b.hs    9f
        stp     d8, d9, [sp, #-64]!
        stp     d10, d11, [sp, #16]
        stp     d12, d13, [sp, #32]
        stp     d14, d15, [sp, #48]
        adrl    x9, g_h2
        ldr     x14, [x9, #H2_K]
        ldr     x10, [x9, #H2_P]
        ldr     x16, [x9, #H2_M]
        ldr     q29, [x9, #H2_KAPPA]
        lsl     x12, x14, #1
        add     x12, x12, #2 * H2_COLS          // bytes in a four
        mov     x9, #80
        madd    x16, x1, x9, x16
        madd    x10, x1, x12, x10
        add     x11, x10, #8
        add     x7, x0, x1, lsl #4
        sub     x2, x2, x1
        mov     w6, #0x43000000
        dup     v31.4s, w6
        mov     w6, #0xff800000
        dup     v28.4s, w6
        movi    v15.16b, #15
        adr     x6, k_code
        ldr     q14, [x6]
        .irp    r, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27
        movi    v\r\().2d, #0
        .endr
        sub     x14, x14, #H2_COLS
        lsr     x14, x14, #5                    // turns of 64 bytes of codes
        mov     x0, #16
        mov     x13, #H2_PF
        adrl    x15, g_h2d
        ldr     d8, [x10], #16
        ld1     {v8.d}[1], [x11], x0
        ldr     d9, [x10], #16
        ld1     {v9.d}[1], [x11], x0

4:      prfm    pldl1keep, [x16, #80]           // ask for the next four's 80 bytes
        prfm    pldl1keep, [x16, #144]
        mov     x12, x14
        mov     x9, x15
        ldr     d0, [x9]
        ldr     d1, [x9, #8]
        and     v10.16b, v8.16b, v15.16b
        ushr    v11.16b, v8.16b, #4
        tbl     v10.16b, {v14.16b}, v10.16b
        tbl     v11.16b, {v14.16b}, v11.16b
6:      h2turn  1
        h2turn  0
        subs    x12, x12, #1
        b.ne    6b
        mov     x12, #H2_COLS / 16              // the kept columns, 64 bytes a turn
7:      sdot    v24.4s, v8.16b, v0.4b[0]
        ldr     d10, [x10], #16
        sdot    v25.4s, v8.16b, v1.4b[0]
        ldr     d2, [x9, #16]
        ld1     {v10.d}[1], [x11], x0
        prfm    pldl1keep, [x10, x13]
        sdot    v26.4s, v9.16b, v0.4b[1]
        ldr     d11, [x10], #16
        sdot    v27.4s, v9.16b, v1.4b[1]
        ldr     d3, [x9, #24]
        ld1     {v11.d}[1], [x11], x0
        sdot    v24.4s, v10.16b, v2.4b[0]
        ldr     d8, [x10], #16
        sdot    v25.4s, v10.16b, v3.4b[0]
        ldr     d0, [x9, #32]
        ld1     {v8.d}[1], [x11], x0
        sdot    v26.4s, v11.16b, v2.4b[1]
        ldr     d9, [x10], #16
        sdot    v27.4s, v11.16b, v3.4b[1]
        ldr     d1, [x9, #40]
        ld1     {v9.d}[1], [x11], x0
        add     x9, x9, #32
        subs    x12, x12, #1
        b.ne    7b
        add     v16.4s, v16.4s, v18.4s          // the four rows' sums, as floats
        add     v20.4s, v20.4s, v22.4s
        add     v17.4s, v17.4s, v19.4s
        add     v21.4s, v21.4s, v23.4s
        add     v16.4s, v16.4s, v20.4s
        add     v17.4s, v17.4s, v21.4s
        add     v24.4s, v24.4s, v26.4s
        add     v25.4s, v25.4s, v27.4s
        scvtf   v16.4s, v16.4s
        scvtf   v17.4s, v17.4s
        scvtf   v24.4s, v24.4s
        scvtf   v25.4s, v25.4s
        ldp     q4, q5, [x16]
        ldp     q6, q7, [x16, #32]
        ldr     q30, [x16, #64]
        add     x16, x16, #80
        fmla    v17.4s, v16.4s, v31.4s          // levels . X
        fmla    v25.4s, v24.4s, v31.4s          // kept weights . X
        fmul    v4.4s, v4.4s, v17.4s
        fmla    v4.4s, v5.4s, v25.4s
        fmul    v4.4s, v4.4s, v29.s[0]          // the coarse logit
        fmul    v6.4s, v6.4s, v29.s[1]          // and how far off it may be
        fmla    v6.4s, v7.4s, v29.s[2]
        fmla    v6.4s, v30.4s, v29.s[3]
        fadd    v5.4s, v4.4s, v6.4s
        fsub    v4.4s, v4.4s, v6.4s
        str     q5, [x7], #16
        fmaxnm  v28.4s, v28.4s, v4.4s
        .irp    r, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27
        movi    v\r\().2d, #0
        .endr
        subs    x2, x2, #1
        b.ne    4b
        fmaxnmv s28, v28.4s
        adrl    x9, g_h2l
        add     x9, x9, x3, lsl #6
        str     s28, [x9]
        ldp     d14, d15, [sp, #48]
        ldp     d12, d13, [sp, #32]
        ldp     d10, d11, [sp, #16]
        ldp     d8, d9, [sp], #64
9:      ret

// ----------------------------------------------------------------------------
// u64 head2_scan(const float *out)
// The rows whose upper limit reaches the largest lower limit, listed.
// ----------------------------------------------------------------------------
fn head2_scan
        adrl    x9, g_h2
        adrl    x10, g_h2l
        ldr     s0, [x10]
        mov     x11, #1
1:      ldr     s1, [x10, #64]!
        fmaxnm  s0, s0, s1
        add     x11, x11, #1
        cmp     x11, #8
        b.lo    1b
        dup     v1.4s, v0.s[0]
        ldr     x11, [x9, #H2_N]
        ldr     x12, [x9, #H2_CAND]
        mov     x13, #0
        mov     x14, #0
2:      ldr     q2, [x0], #16
        fcmge   v2.4s, v2.4s, v1.4s
        xtn     v2.4h, v2.4s
        fmov    x15, d2
        cbz     x15, 4f
        .irp    i, 0, 1, 2, 3
        tbz     x15, #16 * \i, 3f
        add     x16, x13, #\i
        str     w16, [x12, x14, lsl #2]
        add     x14, x14, #1
3:
        .endr
4:      add     x13, x13, #4
        cmp     x13, x11
        b.lo    2b
        mov     x0, x14
        ret

        .balign 16
k_code: .byte   -109, -83, -65, -50, -38, -26, -16, -5, 5, 16, 26, 38, 50, 65, 83, 109
k_level:
        .float  -109, -83, -65, -50, -38, -26, -16, -5, 5, 16, 26, 38, 50, 65, 83, 109
k_mid:  .float  -96, -74, -57.5, -44, -32, -21, -10.5, 0, 10.5, 21, 32, 44, 57.5, 74, 96
        .balign 8
k_051:  .double 0.51

        .bss
        .balign 64
        .global g_h2
g_h2:   .space  128
g_h2l:  .space  8 * 64                          // each thread's largest lower limit
g_h2d:  .space  2 * H2_MAXK + 64                // digits, coarse order: [K/8][h, l][8]
g_h2f:  .space  4 * H2_MAXK                     // the vector as the kernel takes it
g_h2s:  .space  8 * 8192                        // init: marks; then each thread's own (head2_rows)
