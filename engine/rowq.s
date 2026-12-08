// ============================================================================
// engine/rowq.s -- the layers' matmuls: row-scaled weights and 15-bit activations.
//
// A matrix is kept a second time with one scale per row, the largest of the
// row's block scales, and its weights rounded again to that scale.
//
// An activation vector is quantised to 15 bits with one scale, as two int8
// digits: X = 128 h + l, |X| <= 16256, h in [-127, 127], l in [-64, 63].
// A row's result is then one integer, 128 (w . h) + (w . l), times the two
// scales: nothing but the last two multiplications is rounded, and the sums
// are the same in any order and on any number of cores.
//
// The layout is the Cortex-A55's. It issues one vector instruction a cycle,
// and a 16-byte load costs a cycle of its own (engine/matmul.s). So sixteen
// bytes of weights are loaded once and used for eight dot products: they are
// four columns of four rows, and `sdot` by element multiplies each row's four
// by the same four digits of a vector. Four vectors' two digits are eight
// such products, into eight registers of four row sums each.
//
//   weights  [N/8 rows][K/8 columns][column half][row half][row][column], a
//            byte each: 64 bytes for eight rows by eight columns
//   digits   [vector / 4][K/8][vector % 4][h, l][8]: 64 bytes for eight
//            columns of four vectors; but one or two vectors left over
//            from the fours have each their own, [K/8][h, l][8]
//
//   void rowq_convert(const void *W, s8 *dst, float *S, u64 N, u64 K)
//   float rowq_row(const void *row, s8 *dst, u64 K)
//   void rowq_max(const float *x, u64 c0, u64 c1, u64 n, u64 stride, u64 t)
//                      thread t's part of quantising n vectors: the largest
//                      |x| among values 16 c0 up to 16 c1 of each
//   void rowq_scales(u64 n)            each vector's scale, from every thread's
//   void rowq_digits(const float *x, u64 c0, u64 c1, u64 n, u64 stride)
//                      the digits of those values of each vector; and if
//                      g_rqa names a place, there too, as the NPU takes
//                      them (npu.s): [2 n][K], a vector's h and then its l
//   void rowq_blank(u64 v, u64 K)      no vector v: zeros
//   void rowq_range(const s8 *Wn, float *out, u64 K, u64 g0, u64 g1, u64 n,
//                   u64 stride, u64 t) rows 8 g0 up to 8 g1; g_rqp says
//                                      whether out is set or added to. With
//                                      t below 4, only the eights of rows
//                                      whose weights start in quarter t of
//                                      64 KiB of memory.
//   void rowq_fin(const s32 *C, float *out, u64 line, u64 q0, u64 q1, u64 n,
//                 u64 stride)          rows 4 q0 up to 4 q1 from integer sums
//                                      computed elsewhere (the NPU), by
//                                      rowq_range's last instructions
// N is a multiple of 8, K of 32 and at most RQ_MAXK. The vectors of a batch
// are quantised first, in the three steps above, and those missing from its
// last four blanked.
//
// Origin: ours; no reference. Design decision D11 (docs/DESIGN.md): this is
// not upstream's arithmetic, and replies are not the reference engine's.
// tests/rowq.py states the arithmetic in numpy and compares byte for byte.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .equ    RQ_MAXK, 4096
        .equ    RQ_QUAD, 15                     // log2 of four vectors' digits: 8 RQ_MAXK bytes
        .equ    RQ_THREADS, 8                   // threads that may quantise
        .equ    RQ_MSH, 8                       // log2 of a thread's maxima: 4 BATCH bytes or more
        .equ    RQ_PF1, 1024                    // a vector alone asks for its weights this far ahead
        .equ    RQ_SUMS, BATCH / 4 * 256        // the sums on rowq_range's stack; then its thread and next rows
        .equ    RQ_COLS, 512                    // columns at a time: 4 KiB of eight rows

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

// u1 w, ah, al, dh, dl, i, lo: one vector's two dot products of the weights
// v\w with column half \i of its digits v\dh and v\dl, and beside the first
// the weights four registers on.
.macro  u1 w, ah, al, dh, dl, i, lo
        sdot    v\ah\().4s, v\w\().16b, v\dh\().4b[\i]
        ldr     d\lo, [x10], #16
        sdot    v\al\().4s, v\w\().16b, v\dl\().4b[\i]
.endm

// fin h, l, s: v\h = float(128 v\h + v\l) * (v\s * v4.s[0]). Uses v16, v17.
.macro  fin h, l, s
        sxtl    v16.2d, v\h\().2s
        sxtl2   v17.2d, v\h\().4s
        shl     v16.2d, v16.2d, #7
        shl     v17.2d, v17.2d, #7
        saddw   v16.2d, v16.2d, v\l\().2s
        saddw2  v17.2d, v17.2d, v\l\().4s
        scvtf   v16.2d, v16.2d                  // exact: under 2^53
        scvtf   v17.2d, v17.2d
        fcvtn   v16.2s, v16.2d
        fcvtn2  v16.4s, v17.2d
        fmul    v17.4s, v\s\().4s, v4.s[0]
        fmul    v\h\().4s, v16.4s, v17.4s
.endm

        .text

// ----------------------------------------------------------------------------
// void rowq_convert(const void *W, s8 *dst, float *S, u64 N, u64 K)
// A 32-value block of a row is eight fours of columns, 32 bytes apart in the
// row's place among its eight.
// ----------------------------------------------------------------------------
fn rowq_convert
        lsr     x6, x4, #5                      // blocks in a row
        mov     x13, #32
        mov     x5, #0                          // row
1:      cmp     x5, x3
        b.hs    9f
        add     x10, x0, x4                     // the row's scales
        movi    v0.2d, #0
        mov     x12, x6
2:      ldr     h1, [x10], #2
        fcvt    s1, h1
        fmaxnm  s0, s0, s1
        subs    x12, x12, #1
        b.ne    2b
        str     s0, [x2], #4
        lsr     x11, x5, #3                     // its eight's weights
        mul     x11, x11, x4
        add     x11, x1, x11, lsl #3
        and     x12, x5, #7
        add     x11, x11, x12, lsl #2
        mov     x9, x0
        add     x10, x0, x4
        mov     x12, x6
3:      ldr     h1, [x10], #2
        fcvt    s1, h1
        movi    v2.2d, #0
        fcmp    s0, #0.0
        b.eq    4f
        fdiv    s2, s1, s0
4:      dup     v2.4s, v2.s[0]
        ldp     q3, q4, [x9], #32
        cv      3
        cv      4
        st1     {v3.s}[0], [x11], x13
        st1     {v3.s}[1], [x11], x13
        st1     {v3.s}[2], [x11], x13
        st1     {v3.s}[3], [x11], x13
        st1     {v4.s}[0], [x11], x13
        st1     {v4.s}[1], [x11], x13
        st1     {v4.s}[2], [x11], x13
        st1     {v4.s}[3], [x11], x13
        subs    x12, x12, #1
        b.ne    3b
        add     x0, x0, x4
        add     x0, x0, x4, lsr #4
        add     x5, x5, #1
        b       1b
9:      ret

// ----------------------------------------------------------------------------
// float rowq_row(const void *row, s8 *dst, u64 K)
// One filed row at its row scale, in column order: what rowq_convert gives
// it. Returns the scale.
// ----------------------------------------------------------------------------
fn rowq_row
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

// slot: x11 = where the digits of vector x1 of x3 go, for its first eight
// columns; x12 = bytes from there to the next eight's.
slot:   and     x11, x1, #~3
        sub     x11, x3, x11                    // vectors from its four's first on
        cmp     x11, #2
        b.hi    1f
        adrl    x11, g_rqx1
        and     x12, x1, #3
        add     x11, x11, x12, lsl #RQ_QUAD - 2
        mov     x12, #16
        ret
1:      adrl    x11, g_rqx
        lsr     x12, x1, #2
        add     x11, x11, x12, lsl #RQ_QUAD
        and     x12, x1, #3
        add     x11, x11, x12, lsl #4
        mov     x12, #64
        ret

// ----------------------------------------------------------------------------
// void rowq_blank(u64 v, u64 K)
// ----------------------------------------------------------------------------
fn rowq_blank
        adrl    x11, g_rqx
        lsr     x12, x0, #2
        add     x11, x11, x12, lsl #RQ_QUAD
        and     x12, x0, #3
        add     x11, x11, x12, lsl #4
1:      stp     xzr, xzr, [x11], #64
        subs    x1, x1, #8
        b.ne    1b
        ret

// ----------------------------------------------------------------------------
// void rowq_max(const float *x, u64 c0, u64 c1, u64 n, u64 stride, u64 t)
// ----------------------------------------------------------------------------
fn rowq_max
        adrl    x9, g_rqm
        add     x9, x9, x5, lsl #RQ_MSH
        add     x0, x0, x1, lsl #6
        sub     x2, x2, x1
1:      mov     x10, x0
        mov     x11, x2
        movi    v0.2d, #0
2:      ldp     q1, q2, [x10]
        ldp     q3, q4, [x10, #32]
        add     x10, x10, #64
        fabs    v1.4s, v1.4s
        fabs    v2.4s, v2.4s
        fabs    v3.4s, v3.4s
        fabs    v4.4s, v4.4s
        fmaxnm  v1.4s, v1.4s, v2.4s
        fmaxnm  v3.4s, v3.4s, v4.4s
        fmaxnm  v0.4s, v0.4s, v1.4s
        fmaxnm  v0.4s, v0.4s, v3.4s
        subs    x11, x11, #1
        b.ne    2b
        fmaxnmv s0, v0.4s
        str     s0, [x9], #4
        add     x0, x0, x4
        subs    x3, x3, #1
        b.ne    1b
        ret

// ----------------------------------------------------------------------------
// void rowq_scales(u64 n)
// A vector's scale is its largest |x| / 16256; g_rqk is what its values are
// multiplied by (infinite for a zero vector: 0 times it converts to 0). The
// threads' maxima are cleared for the next vectors.
// ----------------------------------------------------------------------------
fn rowq_scales
        adrl    x9, g_rqm
        adrl    x10, g_rqs
        mov     w11, #16256
        scvtf   s1, w11
        mov     x12, #0
1:      movi    v0.2d, #0
        mov     x13, #0
2:      add     x14, x9, x13, lsl #RQ_MSH
        ldr     s2, [x14, x12, lsl #2]
        str     wzr, [x14, x12, lsl #2]
        fmaxnm  s0, s0, s2
        add     x13, x13, #1
        cmp     x13, #RQ_THREADS
        b.lo    2b
        fdiv    s2, s0, s1
        str     s2, [x10, x12, lsl #2]
        fdiv    s3, s1, s0
        add     x14, x10, #4 * BATCH
        str     s3, [x14, x12, lsl #2]
        add     x12, x12, #1
        cmp     x12, x0
        b.lo    1b
        ret

// ----------------------------------------------------------------------------
// void rowq_digits(const float *x, u64 c0, u64 c1, u64 n, u64 stride)
// Sixteen values are two lines of the digits, so threads with different
// values write different lines.
// ----------------------------------------------------------------------------
fn rowq_digits
        mov     x13, x30
        mov     w9, #16256
        dup     v17.4s, w9
        neg     v18.4s, v17.4s
        movi    v19.4s, #64
        add     x0, x0, x1, lsl #6
        sub     x2, x2, x1
        mov     x14, x1
        mov     x15, #0                         // vector
        adrl    x16, g_rqs + 4 * BATCH
        adrl    x5, g_rqa                       // the NPU's copy, if it takes one
        ldp     x5, x6, [x5]
1:      ld1r    {v3.4s}, [x16], #4
        mov     x1, x15
        bl      slot
        lsl     x17, x12, #1
        madd    x11, x14, x17, x11
        lsl     x7, x15, #1                     // its two lines of this vector
        madd    x7, x7, x6, x5
        add     x7, x7, x14, lsl #4
        add     x8, x7, x6
        mov     x9, x0
        mov     x10, x2
2:      ldp     q4, q5, [x9], #32
        ldp     q6, q7, [x9], #32
        .irp    t, 4, 5, 6, 7
        fmul    v\t\().4s, v\t\().4s, v3.4s
        fcvtns  v\t\().4s, v\t\().4s
        smin    v\t\().4s, v\t\().4s, v17.4s
        smax    v\t\().4s, v\t\().4s, v18.4s
        .endr
        .irp    t, 4, 5, 6, 7                   // v2t = h, vt = l
        add     v2\t\().4s, v\t\().4s, v19.4s
        sshr    v2\t\().4s, v2\t\().4s, #7
        shl     v16.4s, v2\t\().4s, #7
        sub     v\t\().4s, v\t\().4s, v16.4s
        .endr
        xtn     v24.4h, v24.4s
        xtn2    v24.8h, v25.4s
        xtn     v26.4h, v26.4s
        xtn2    v26.8h, v27.4s
        xtn     v24.8b, v24.8h
        xtn2    v24.16b, v26.8h
        xtn     v4.4h, v4.4s
        xtn2    v4.8h, v5.4s
        xtn     v6.4h, v6.4s
        xtn2    v6.8h, v7.4s
        xtn     v4.8b, v4.8h
        xtn2    v4.16b, v6.8h
        cbz     x5, 25f
        str     q24, [x7], #16
        str     q4, [x8], #16
25:     mov     d25, v24.d[1]
        mov     d5, v4.d[1]
        str     d24, [x11]                      // eight columns: h, l
        str     d4, [x11, #8]
        add     x17, x11, x12
        str     d25, [x17]                      // and the next eight
        str     d5, [x17, #8]
        add     x11, x17, x12
        subs    x10, x10, #1
        b.ne    2b
        cbz     x5, 28f
        sub     x9, x7, x2, lsl #4              // out of the caches, to memory
        bic     x9, x9, #63
26:     dc      cvac, x9
        add     x9, x9, #64
        cmp     x9, x7
        b.lo    26b
        sub     x9, x8, x2, lsl #4
        bic     x9, x9, #63
27:     dc      cvac, x9
        add     x9, x9, #64
        cmp     x9, x8
        b.lo    27b
28:     add     x0, x0, x4
        add     x15, x15, #1
        cmp     x15, x3
        b.lo    1b
        ret     x13

// ----------------------------------------------------------------------------
// void rowq_range(const s8 *Wn, float *out, u64 K, u64 g0, u64 g1, u64 n,
//                 u64 stride)
// Eight rows at a time, RQ_COLS columns of them at a time: 4 KiB of weights,
// used for the batch's first four vectors and then for its other four, with
// the sums on the stack between. The weights are not asked for ahead: on the
// board that cost three cycles a turn and the core's own prefetcher did as
// well.
//
// The loop, 64 bytes of weights a turn. v0-v7 are the four vectors' digits
// for these eight columns, eight bytes each; v8 and v9 take the weights in
// turn; v16-v23 are the sums of rows 0-3 and v24-v31 of rows 4-7, a register
// for each vector's digit. What is loaded is loaded a few instructions
// before its use, eight bytes beside a dot product, and the second eight of
// a register of weights in a cycle of its own, with what integer work there
// is beside it: 37 cycles a turn if the core does as measured. The last turn
// reads 16 bytes of weights and 56 of digits beyond its own.
//
// One or two vectors left over for a pass are taken each alone, by a loop of
// two such turns with only that vector's two digits: 12 cycles for 64 bytes.
// Its weights go through v8-v15 in turn, loaded four registers ahead and
// their second eight bytes three ahead; the digits alternate between v0, v1
// and v2, v3. It reads 64 bytes of weights beyond its own. Three are taken
// as four, the fourth blank. A vector alone in its batch (a decoded token) has
// its weights straight from memory, as fast as memory gives them, so this
// loop asks for every line RQ_PF1 bytes ahead, and from the end of eight
// rows for the first lines of the eight this core takes next.
// x19 Wn, x20 out, x21 K, x22 the eight rows, x23 g1, x24 n, x25 stride,
// x26 the chunk's weights, x27 columns left, x28 bytes into the digits.
// ----------------------------------------------------------------------------
fn rowq_range
        stp     x29, x30, [sp, #-160]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        stp     d8, d9, [sp, #96]
        stp     d10, d11, [sp, #112]
        stp     d12, d13, [sp, #128]
        stp     d14, d15, [sp, #144]
        sub     sp, sp, #RQ_SUMS + 32
        str     x7, [sp, #RQ_SUMS]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        mov     x22, x3
        mov     x23, x4
        mov     x24, x5
        mov     x25, x6
        mov     x0, #16
        bl      rq_next
1:      cmp     x22, x23
        b.hs    9f
        mov     x8, x22                         // the eight rows after these, and
        add     x22, x22, #1                    // how far beyond this eight's end
        bl      rq_next                         // they are
        str     x22, [sp, #RQ_SUMS + 8]
        sub     x9, x22, x8
        sub     x9, x9, #1
        mul     x9, x9, x21
        lsl     x9, x9, #3
        str     x9, [sp, #RQ_SUMS + 16]
        mov     x22, x8
        mov     x9, sp                          // clear the sums
        mov     x10, #BATCH / 4
11:     .irp    o, 0, 32, 64, 96, 128, 160, 192, 224
        stp     xzr, xzr, [x9, #\o]
        stp     xzr, xzr, [x9, #\o + 16]
        .endr
        add     x9, x9, #256
        subs    x10, x10, #1
        b.ne    11b
        mul     x26, x22, x21
        add     x26, x19, x26, lsl #3
        mov     x27, x21
        mov     x28, #0
2:      mov     x17, #RQ_COLS                   // x17 columns in this chunk
        cmp     x27, x17
        csel    x17, x27, x17, lo
        mov     x14, #0                         // x14 the first of four vectors
        mov     x15, sp
3:      sub     x2, x24, x14
        cmp     x2, #2
        b.hi    35f

        mov     x7, #0                          // one or two left: each alone
31:     add     x1, x15, x7, lsl #5
        ldp     q16, q17, [x1]
        ldp     q24, q25, [x1, #128]
        adrl    x9, g_rqx1
        add     x9, x9, x7, lsl #RQ_QUAD - 2
        add     x9, x9, x28, lsr #2
        mov     x10, x26
        add     x11, x26, #8
        lsr     x12, x17, #4                    // turns: 128 bytes of weights each
        mov     x5, #0
        mov     x13, #RQ_PF1 - 80               // (x10 is 80 into the turn at the
                                                // first prfm, and 144 at the second)
                                                // the rows' last RQ_PF1 bytes ask
        cmp     x27, x17                        // for the rows this core takes
        b.hi    311f                            // next, if those are not the
        ldr     x6, [sp, #RQ_SUMS + 16]         // next in memory
        cbz     x6, 311f
        mov     x5, #RQ_PF1 / 128
        cmp     x5, x12
        csel    x5, x12, x5, hi
        sub     x12, x12, x5
311:
        ldr     d8, [x10], #16
        ldr     d9, [x10], #16
        ldr     d10, [x10], #16
        ldr     d11, [x10], #16
        ld1     {v8.d}[1], [x11], x0
        ld1     {v9.d}[1], [x11], x0
        ld1     {v10.d}[1], [x11], x0
        ldp     d0, d1, [x9]
        cbz     x12, 33f
32:     u1      8, 16, 17, 0, 1, 0, 12
        ldr     d2, [x9, #16]
        ld1     {v11.d}[1], [x11], x0
        prfm    pldl1keep, [x10, x13]
        u1      9, 24, 25, 0, 1, 0, 13
        ldr     d3, [x9, #24]
        ld1     {v12.d}[1], [x11], x0
        u1      10, 16, 17, 0, 1, 1, 14
        ld1     {v13.d}[1], [x11], x0
        u1      11, 24, 25, 0, 1, 1, 15
        ld1     {v14.d}[1], [x11], x0
        u1      12, 16, 17, 2, 3, 0, 8
        ldr     d0, [x9, #32]
        ld1     {v15.d}[1], [x11], x0
        prfm    pldl1keep, [x10, x13]
        u1      13, 24, 25, 2, 3, 0, 9
        ldr     d1, [x9, #40]
        ld1     {v8.d}[1], [x11], x0
        u1      14, 16, 17, 2, 3, 1, 10
        ld1     {v9.d}[1], [x11], x0
        subs    x12, x12, #1
        u1      15, 24, 25, 2, 3, 1, 11
        ld1     {v10.d}[1], [x11], x0
        add     x9, x9, #32
        b.ne    32b
33:     cbz     x5, 34f
        mov     x12, x5
        mov     x5, #0
        add     x13, x13, x6
        b       32b
34:
        add     x1, x15, x7, lsl #5
        stp     q16, q17, [x1]
        stp     q24, q25, [x1, #128]
        add     x7, x7, #1
        sub     x2, x24, x14
        cmp     x7, x2
        b.lo    31b
        b       39f

35:     ldp     q16, q17, [x15, #0]             // three or four: together
        ldp     q18, q19, [x15, #32]
        ldp     q20, q21, [x15, #64]
        ldp     q22, q23, [x15, #96]
        ldp     q24, q25, [x15, #128]
        ldp     q26, q27, [x15, #160]
        ldp     q28, q29, [x15, #192]
        ldp     q30, q31, [x15, #224]
        adrl    x9, g_rqx
        add     x9, x9, x14, lsl #RQ_QUAD - 2
        add     x9, x9, x28                     // their digits for these columns
        mov     x10, x26
        add     x11, x26, #8
        lsr     x12, x17, #3
        ldr     d8, [x10], #16
        ld1     {v8.d}[1], [x11], x0
        ldp     d0, d1, [x9]
        ldp     d2, d3, [x9, #16]
        ldp     d4, d5, [x9, #32]
        ldr     d6, [x9, #48]
4:      sdot    v16.4s, v8.16b, v0.4b[0]        // rows 0-3, columns 0-3
        ldr     d9, [x10], #16
        sdot    v17.4s, v8.16b, v1.4b[0]
        ldr     d7, [x9, #56]
        sdot    v18.4s, v8.16b, v2.4b[0]
        sdot    v19.4s, v8.16b, v3.4b[0]
        ld1     {v9.d}[1], [x11], x0
        add     x9, x9, #64
        sdot    v20.4s, v8.16b, v4.4b[0]
        sdot    v21.4s, v8.16b, v5.4b[0]
        sdot    v22.4s, v8.16b, v6.4b[0]
        sdot    v23.4s, v8.16b, v7.4b[0]
        sdot    v24.4s, v9.16b, v0.4b[0]        // rows 4-7, columns 0-3
        ldr     d8, [x10], #16
        sdot    v25.4s, v9.16b, v1.4b[0]
        sdot    v26.4s, v9.16b, v2.4b[0]
        sdot    v27.4s, v9.16b, v3.4b[0]
        ld1     {v8.d}[1], [x11], x0
        sdot    v28.4s, v9.16b, v4.4b[0]
        sdot    v29.4s, v9.16b, v5.4b[0]
        sdot    v30.4s, v9.16b, v6.4b[0]
        sdot    v31.4s, v9.16b, v7.4b[0]
        sdot    v16.4s, v8.16b, v0.4b[1]        // rows 0-3, columns 4-7
        ldr     d9, [x10], #16
        sdot    v17.4s, v8.16b, v1.4b[1]
        sdot    v18.4s, v8.16b, v2.4b[1]
        sdot    v19.4s, v8.16b, v3.4b[1]
        ld1     {v9.d}[1], [x11], x0
        subs    x12, x12, #1
        sdot    v20.4s, v8.16b, v4.4b[1]
        sdot    v21.4s, v8.16b, v5.4b[1]
        sdot    v22.4s, v8.16b, v6.4b[1]
        sdot    v23.4s, v8.16b, v7.4b[1]
        sdot    v24.4s, v9.16b, v0.4b[1]        // rows 4-7, columns 4-7; and
        ldr     d8, [x10], #16                  // the next turn's weights and
        sdot    v25.4s, v9.16b, v1.4b[1]        // digits
        ldr     d0, [x9, #0]
        sdot    v26.4s, v9.16b, v2.4b[1]
        ldr     d1, [x9, #8]
        sdot    v27.4s, v9.16b, v3.4b[1]
        ldr     d2, [x9, #16]
        ld1     {v8.d}[1], [x11], x0
        sdot    v28.4s, v9.16b, v4.4b[1]
        ldr     d3, [x9, #24]
        sdot    v29.4s, v9.16b, v5.4b[1]
        ldr     d4, [x9, #32]
        sdot    v30.4s, v9.16b, v6.4b[1]
        ldr     d5, [x9, #40]
        sdot    v31.4s, v9.16b, v7.4b[1]
        ldr     d6, [x9, #48]
        b.ne    4b
        stp     q16, q17, [x15, #0]
        stp     q18, q19, [x15, #32]
        stp     q20, q21, [x15, #64]
        stp     q22, q23, [x15, #96]
        stp     q24, q25, [x15, #128]
        stp     q26, q27, [x15, #160]
        stp     q28, q29, [x15, #192]
        stp     q30, q31, [x15, #224]
39:     add     x15, x15, #256
        add     x14, x14, #4
        cmp     x14, x24
        b.lo    3b
        add     x26, x26, x17, lsl #3
        add     x28, x28, x17, lsl #3
        subs    x27, x27, x17
        b.ne    2b

        adrl    x9, g_rqp                       // each vector's eight results
        ldp     x9, x16, [x9]
        add     x9, x9, x22, lsl #5
        ldp     q6, q7, [x9]                    // the rows' scales
        adrl    x12, g_rqs
        add     x13, x20, x22, lsl #5
        mov     x14, #0
5:      lsr     x9, x14, #2
        mov     x15, sp
        add     x15, x15, x9, lsl #8
        and     x9, x14, #3
        add     x15, x15, x9, lsl #5
        ldp     q0, q1, [x15]
        ldp     q2, q3, [x15, #128]
        ldr     s4, [x12, x14, lsl #2]
        fin     0, 1, 6
        fin     2, 3, 7
        cbz     x16, 6f
        ldp     q16, q17, [x13]                 // added to what is there
        fadd    v0.4s, v16.4s, v0.4s
        fadd    v2.4s, v17.4s, v2.4s
6:      stp     q0, q2, [x13]
        add     x13, x13, x25
        add     x14, x14, #1
        cmp     x14, x24
        b.lo    5b
        ldr     x22, [sp, #RQ_SUMS + 8]
        b       1b
9:      add     sp, sp, #RQ_SUMS + 32
        ldp     d14, d15, [sp, #144]
        ldp     d12, d13, [sp, #128]
        ldp     d10, d11, [sp, #112]
        ldp     d8, d9, [sp, #96]
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #160
        ret

// ----------------------------------------------------------------------------
// void rowq_fin(const s32 *C, float *out, u64 line, u64 q0, u64 q1,
//               u64 n, u64 stride)
// Rows 4 q0 up to 4 q1 from their integer sums, computed elsewhere (npu.s):
// C is [2 n] lines, `line` bytes apart, vector v's sums with its high digits
// and then with its low. The arithmetic is rowq_range's; g_rqp says whether
// out is set or added to.
// ----------------------------------------------------------------------------
fn rowq_fin
        adrl    x9, g_rqp
        ldp     x9, x16, [x9]
        adrl    x12, g_rqs
        add     x9, x9, x3, lsl #4
        add     x0, x0, x3, lsl #4
        add     x1, x1, x3, lsl #4
        sub     x4, x4, x3
1:      ldr     s4, [x12], #4                   // the vector's scale
        mov     x11, x0
        add     x10, x0, x2
        mov     x13, x1
        mov     x14, x9
        mov     x15, x4
2:      ldr     q0, [x11], #16
        ldr     q1, [x10], #16
        ldr     q6, [x14], #16
        fin     0, 1, 6
        cbz     x16, 3f
        ldr     q16, [x13]
        fadd    v0.4s, v16.4s, v0.4s
3:      str     q0, [x13], #16
        subs    x15, x15, #1
        b.ne    2b
        add     x0, x0, x2, lsl #1
        add     x1, x1, x6
        subs    x5, x5, #1
        b.ne    1b
        ret

// rq_next: x22 = the first eight rows from x22 on, below x23, that are this
// thread's: all of them, or with a thread below 4 those whose weights start
// in its quarter. The memory has eight banks of 8 KiB in turn (docs), so
// four cores that keep to a quarter each do not read one bank together,
// but for what of eight rows of 3072 columns lies beyond their quarter.
rq_next:
        ldr     x9, [sp, #RQ_SUMS]
1:      cmp     x22, x23
        b.hs    2f
        cmp     x9, #4
        b.hs    2f
        mul     x10, x22, x21
        ubfx    x10, x10, #11, #2
        cmp     x10, x9
        b.eq    2f
        add     x22, x22, #1
        b       1b
2:      ret

        .bss
        .balign 64
        .global g_rqx
        .global g_rqx1
        .global g_rqs
        .balign 0x10000                         // where the digits lie within 64 KiB
        .space  0x6e00                          // sets how well the caches keep them beside
g_rqx:  .space  (BATCH / 4 << RQ_QUAD) + 64     // the digits, and the last turn's reach
        .balign 0x2000                          // the weights. Measured on the board: a
        .space  0x1fc0                          // prompt is 12% slower 4 KiB from here.
g_rqx1: .space  (2 << RQ_QUAD - 2) + 64         // one or two vectors' own
g_rqs:  .space  4 * BATCH                       // each vector's scale,
        .space  4 * BATCH                       // and (g_rqk) what quantises it
        .balign 64
g_rqm:  .space  RQ_THREADS << RQ_MSH            // [thread][vector] largest |x|
        .balign 64
        .global g_rqp
        .global g_rqa
g_rqa:  .space  16                              // the NPU's vectors and K, or 0 (npu.s)
g_rqp:  .space  16                              // the matmul in hand: its row scales; 1 to add to out
