// ============================================================================
// engine/matmul.s -- Q8_0 weights times a quantised activation vector.
//
// A weight row is K int8 values followed by K/32 half-precision scales, one
// per 32-value block, so rows are K + K/16 bytes apart (.asmbin v2). The
// activation vector is quantised the same way once per matmul, into g_xq and
// g_xs, and every row is then an int8 dot product per block, scaled and summed.
//
// Up to BATCH activation vectors go through one matmul. The rows are taken a
// few at a time, CHUNK bytes of weights, and each chunk is used for every
// vector before the next is read: the first use brings it from memory, the
// rest find it in the L1 cache. Measured on the RK3566: a use from the cache
// costs 0.4 of one from memory. Each vector's arithmetic is as if it were
// alone.
//
// Exported (AAPCS64; no callee-saved register is touched):
//   void  quant_x(const float *x, u64 K, u64 v)        -> vector v's part of g_xq
//   void  matmul_range(const void *W, float *out, u64 K, u64 r0, u64 r1,
//                      u64 n, u64 stride)
//                              out[r] for r0 <= r < r1, for vectors 0 .. n - 1;
//                              vector v's out is v * stride bytes after out
//   void  dequant_row(const void *row, float *out, u64 K)
//   float dot_f32(const float *a, const float *b, u64 n)
//   void  saxpy_f32(float *dst, const float *src, u64 n, float alpha)
// K and n are multiples of 32; K <= MAX_K.
//
// Assemble-time: EXACT=1 builds the verification kernel, which reproduces
// upstream's x86 arithmetic for every weight byte. The default kernel is a
// plain sdot. The two give the same bytes for weights in [-127, 127], which is
// all the exporter writes; they differ only for a weight of -128, where the
// x86 sign trick wraps.
//
// Numerics: float additions happen in upstream's order. Each row runs four
// 8-lane accumulators, one per block of a 128-byte group, reduced as
// (a0 + a1) + (a2 + a3), then within each half, then low half + high half.
// A NaN produced by overflow is negative on x86 and positive here; results
// are stored with x86's sign so the bytes match.
//
// Origin: alesha-pro/llm.asm shared/matmul.asm (FAST_Q8=1, FP16 scales) and
// its A64 translation jpr5/llm.asm aarch64/matmul.s @251f38d (the A64_EXACT
// kernel and "variant 1"), both MIT. Rewritten here for one format and one
// kernel: no FP32-scale path, no kernel selection, compact per-element loops
// outside the row kernel. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .ifndef EXACT
        .equ    EXACT, 0
        .endif
        .equ    MAX_K, 16384
        .equ    XQ_ROW, MAX_K + MAX_K / 8       // g_xq: a vector's values, then its scales
        .equ    CHUNK, 8192

// Accumulator n of 0..3 is the register pair (v2n, vn): v20-v23 hold the low
// four lanes, v0-v3 the high four.

// blk n: one 32-byte block. x12 = weights, x13 = activations, both advanced.
// Accumulator n += float(int8 dot products) * v24.s[n]. Uses v4-v7, v16-v19.
.macro  blk n
        ldp     q4, q5, [x13], #32
        ldp     q6, q7, [x12], #32
        .if     EXACT
        cmlt    v16.16b, v4.16b, #0             // x86: |x| . sign(w, x), where
        cmlt    v17.16b, v5.16b, #0             // sign() negates w with wrap
        abs     v4.16b, v4.16b
        abs     v5.16b, v5.16b
        neg     v18.16b, v6.16b
        neg     v19.16b, v7.16b
        bit     v6.16b, v18.16b, v16.16b
        bit     v7.16b, v19.16b, v17.16b
        .endif
        movi    v16.4s, #0
        movi    v17.4s, #0
        sdot    v16.4s, v4.16b, v6.16b
        sdot    v17.4s, v5.16b, v7.16b
        scvtf   v16.4s, v16.4s
        scvtf   v17.4s, v17.4s
        fmla    v2\n\().4s, v16.4s, v24.s[\n]
        fmla    v\n\().4s, v17.4s, v24.s[\n]
.endm

// maxsel a, b: a = a > b ? a : b, as x86 maxps (b on NaN). Uses v24.
.macro  maxsel a, b
        fcmgt   v24.4s, \a\().4s, \b\().4s
        bif     \a\().16b, \b\().16b, v24.16b
.endm

        .text

// zero_acc: clear the four accumulators.
zero_acc:
        .irp    r, 0, 1, 2, 3, 20, 21, 22, 23
        movi    v\r\().2d, #0
        .endr
        ret

// sum_acc: v20 = low lanes of (a0 + a1) + (a2 + a3), v0 = high lanes.
sum_acc:
        fadd    v20.4s, v20.4s, v21.4s
        fadd    v0.4s, v0.4s, v1.4s
        fadd    v22.4s, v22.4s, v23.4s
        fadd    v2.4s, v2.4s, v3.4s
        fadd    v20.4s, v20.4s, v22.4s
        fadd    v0.4s, v0.4s, v2.4s
        ret

// x86_nan: w5 = bits of s20, with the default NaN given x86's sign.
x86_nan:
        fmov    w5, s20
        mov     w9, #0x7fc00000
        cmp     w5, w9
        b.ne    1f
        orr     w5, w5, #0x80000000
1:      ret

// ----------------------------------------------------------------------------
// void quant_x(const float *x, u64 K, u64 v)
// Per 32-value block: g_xs = max|x| / 127, g_xq = round(x 127 / max|x|),
// clamped to [-127, 127]. The maximum is taken in upstream's order so that a
// NaN among the inputs selects the same value.
// ----------------------------------------------------------------------------
fn quant_x
        adrl    x11, g_xq
        mov     x9, #XQ_ROW
        madd    x11, x2, x9, x11
        add     x12, x11, #MAX_K
        ldr     s25, k_inv127
        mov     w9, #127
        scvtf   s26, w9
        movi    v27.16b, #0x81                  // -127
        movi    v28.4s, #0x4f, lsl #24          // 2^31 as a float
        movi    v29.4s, #0x80, lsl #24          // INT32_MIN
        lsr     x10, x1, #5
        cbz     x10, 4f
1:      ldp     q0, q1, [x0]
        ldp     q2, q3, [x0, #32]
        ldp     q4, q5, [x0, #64]
        ldp     q6, q7, [x0, #96]
        .irp    r, 0, 1, 2, 3, 4, 5, 6, 7
        fabs    v\r\().4s, v\r\().4s
        .endr
        maxsel  v0, v2
        maxsel  v1, v3
        maxsel  v4, v6
        maxsel  v5, v7
        maxsel  v0, v4
        maxsel  v1, v5
        maxsel  v0, v1
        ext     v1.16b, v0.16b, v0.16b, #8
        maxsel  v0, v1
        mov     s1, v0.s[1]
        fcmp    s0, s1
        fcsel   s0, s0, s1, gt                  // max |x|
        fmul    s1, s0, s25
        str     s1, [x12], #4
        movi    d30, #0                         // multiplier, 0 for an all-zero block
        fcmp    s0, #0.0
        b.le    2f
        fdiv    s30, s26, s0
2:      mov     w13, #8
3:      ldr     q0, [x0], #16
        fmul    v0.4s, v0.4s, v30.s[0]
        fcvtns  v1.4s, v0.4s
        fcmgt   v0.4s, v28.4s, v0.4s            // x86 cvtps2dq: INT32_MIN unless
        bif     v1.16b, v29.16b, v0.16b         // the value is below 2^31
        sqxtn   v1.4h, v1.4s
        sqxtn   v1.8b, v1.8h
        smax    v1.8b, v1.8b, v27.8b
        str     s1, [x11], #4
        subs    w13, w13, #1
        b.ne    3b
        subs    x10, x10, #1
        b.ne    1b
4:      ret

// ----------------------------------------------------------------------------
// void matmul_range(const void *W, float *out, u64 K, u64 r0, u64 r1,
//                   u64 n, u64 stride)
// Reads g_xq. Rows are independent: any split of [0, M) into ranges gives
// the same bytes.
// x19 W, x20 out, x21 K, x22 first row of the chunk, x23 r1, x24 its end,
// x25 n, x26 stride, x27 vector.
// ----------------------------------------------------------------------------
fn matmul_range
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        str     x27, [sp, #80]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        mov     x22, x3
        mov     x23, x4
        mov     x25, x5
        mov     x26, x6
1:      cmp     x22, x23
        b.hs    3f
        add     x9, x21, x21, lsr #4            // rows in a chunk: at least one
        mov     x10, #CHUNK
        udiv    x24, x10, x9
        cmp     x24, #0
        cinc    x24, x24, eq
        add     x24, x22, x24
        cmp     x24, x23
        csel    x24, x24, x23, lo
        mov     x27, #0
2:      mov     x0, x19
        madd    x1, x27, x26, x20
        mov     x2, x21
        mov     x3, x22
        mov     x4, x24
        mov     x7, x27
        bl      rows
        add     x27, x27, #1
        cmp     x27, x25
        b.lo    2b
        mov     x22, x24
        b       1b
3:      ldr     x27, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

// rows: out x1 [r] = row r of W x0 . vector x7, for x3 <= r < x4; K x2.
// Uses x5-x17.
rows:   adrl    x9, g_xq
        mov     x5, #XQ_ROW
        madd    x7, x7, x5, x9                  // the vector's values and scales
        sub     x6, x4, x3                      // rows to do
        mov     x17, x30
        add     x1, x1, x3, lsl #2
        add     x10, x2, x2, lsr #4             // bytes between rows
        madd    x11, x3, x10, x0                // first row
        and     x8, x2, #~127                   // bytes in whole 128-byte groups
1:      mov     x12, x11                        // weights
        add     x15, x11, x2                    // their scales
        mov     x13, x7
        add     x16, x7, #MAX_K
        bl      zero_acc
        add     x14, x11, x8
        cmp     x12, x14
        b.hs    3f
2:      add     x5, x12, x2                     // upstream's prefetch address
        prfm    pldl1keep, [x5]
        prfm    pldl1keep, [x5, #64]
        ldr     d24, [x15], #8
        fcvtl   v24.4s, v24.4h
        ldr     q25, [x16], #16
        fmul    v24.4s, v24.4s, v25.4s          // weight scale x activation scale
        blk     0
        blk     1
        blk     2
        blk     3
        cmp     x12, x14
        b.lo    2b
3:      add     x14, x11, x2                    // blocks past the last group
4:      cmp     x12, x14                        // all go to accumulator 0
        b.hs    5f
        ldr     h24, [x15], #2
        fcvt    s24, h24
        ldr     s25, [x16], #4
        fmul    s24, s24, s25
        blk     0
        b       4b
5:      bl      sum_acc
        faddp   v20.4s, v20.4s, v20.4s
        faddp   v0.4s, v0.4s, v0.4s
        faddp   s20, v20.2s
        faddp   s0, v0.2s
        fadd    s20, s20, s0
        bl      x86_nan
        str     w5, [x1], #4
        add     x11, x11, x10
        subs    x6, x6, #1
        b.ne    1b
        ret     x17

// ----------------------------------------------------------------------------
// void dequant_row(const void *row, float *out, u64 K)      out = row as floats
// ----------------------------------------------------------------------------
fn dequant_row
        add     x9, x0, x2                      // scales
        lsr     x10, x2, #5
        cbz     x10, 3f
1:      ldr     h4, [x9], #2
        fcvt    s4, h4
        mov     w11, #8
2:      ldr     s0, [x0], #4
        sxtl    v0.8h, v0.8b
        sxtl    v0.4s, v0.4h
        scvtf   v0.4s, v0.4s
        fmul    v0.4s, v0.4s, v4.s[0]
        str     q0, [x1], #16
        subs    w11, w11, #1
        b.ne    2b
        subs    x10, x10, #1
        b.ne    1b
3:      ret

// ----------------------------------------------------------------------------
// float dot_f32(const float *a, const float *b, u64 n)
// ----------------------------------------------------------------------------
fn dot_f32
        mov     x17, x30
        bl      zero_acc
        cbz     x2, 2f
1:      .irp    n, 0, 1, 2, 3
        ldp     q4, q5, [x0], #32
        ldp     q6, q7, [x1], #32
        fmla    v2\n\().4s, v4.4s, v6.4s
        fmla    v\n\().4s, v5.4s, v7.4s
        .endr
        subs    x2, x2, #32
        b.ne    1b
2:      bl      sum_acc
        fadd    v20.4s, v20.4s, v0.4s
        faddp   v20.4s, v20.4s, v20.4s
        faddp   s20, v20.2s
        bl      x86_nan
        fmov    s0, w5
        ret     x17

// ----------------------------------------------------------------------------
// void saxpy_f32(float *dst, const float *src, u64 n, float alpha)
// dst += alpha src, fused
// ----------------------------------------------------------------------------
fn saxpy_f32
        cbz     x2, 2f
1:      ldp     q1, q2, [x0]
        ldp     q3, q4, [x1], #32
        fmla    v1.4s, v3.4s, v0.s[0]
        fmla    v2.4s, v4.4s, v0.s[0]
        stp     q1, q2, [x0], #32
        subs    x2, x2, #8
        b.ne    1b
2:      ret

        .section .rodata
        .balign 4
k_inv127:       .word   0x3c010204              // 1/127

        .bss
        .balign 64
g_xq:   .space  MAX_K                           // vector 0: quantised activations
g_xs:   .space  MAX_K / 8                       // and their per-block scales
        .space  XQ_ROW * (BATCH - 1)            // the same for vectors 1 and up
