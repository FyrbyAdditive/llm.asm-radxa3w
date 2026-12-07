// ============================================================================
// engine/math.s -- float math for the transformer. No libm.
//
// Exported (AAPCS64; none of them touches a callee-saved register):
//   void   rope_init(double *out, u64 head_dim, float theta)
//   void   rope_cs(float *cos, float *sin, const double *inv_freq,
//                  u64 half_dim, u64 pos)
//   void   rope_apply(float *vec, const float *cos, const float *sin,
//                     u64 n_heads, u64 head_dim)
//   void   rmsnorm(float *out, const float *x, const float *w, u64 n, float eps)
//                                              n a multiple of 32; out may be x
//   void   softmax(float *x, u64 n)            n >= 1
//   void   silu_mul(float *gate, const float *up, u64 n)   n a multiple of 4
//   void   vec_add(float *dst, const float *src, u64 n)    n a multiple of 8
//   u64    argmax(const float *x, u64 n)       first index of the maximum
//   u64    sample_top_p(const float *logits, float *probs, u64 vocab,
//                       float temp, float topp, u64 *rng)
//
// File-private helpers, each with its own contract (stated at the routine):
//   expf4, expf1, sincos64, log64, exp64, poly64
// Callers in this file keep live values in x13-x15 and v16-v23, which no
// helper touches.
//
// Numerics: every routine performs the same floating-point operations in the
// same order as upstream's x86 code, so results are bit-identical to it:
// fused where upstream fuses, separate where it does not, and compare-and-
// select wherever x86 min/max semantics (second operand on NaN or equal
// zeros) differ from fmin/fmax.
//
// Origin: alesha-pro/llm.asm shared/math.asm (algorithms and constants) and
// its A64 translation jpr5/llm.asm aarch64/math.s @251f38d, both MIT.
// Rewritten here: 4-lane exp kernel in place of the paired 8-lane one,
// table-driven Horner loops, no callee-saved state. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"

        .text

// ----------------------------------------------------------------------------
// expf4: v0 = exp(v0), 4 x f32.         Clobbers x9, x10, v1-v5.
// Input below -87.34, or NaN, gives +0. Input above 88.38 is clamped.
// Cody-Waite reduction by ln 2, degree-6 polynomial, scale by 2^k.
// ----------------------------------------------------------------------------
expf4:
        adr     x9, k_expf
        ld1r    {v1.4s}, [x9], #4               // lowest input
        fcmge   v5.4s, v0.4s, v1.4s             // lanes that keep a result
        fcmgt   v2.4s, v0.4s, v1.4s
        bif     v0.16b, v1.16b, v2.16b          // x = x > lo ? x : lo
        ld1r    {v1.4s}, [x9], #4               // highest input
        fcmgt   v2.4s, v1.4s, v0.4s
        bif     v0.16b, v1.16b, v2.16b          // x = x < hi ? x : hi
        ld1r    {v1.4s}, [x9], #4               // log2(e)
        fmul    v2.4s, v0.4s, v1.4s
        frintn  v2.4s, v2.4s                    // k
        ld1r    {v1.4s}, [x9], #4               // ln2, high part
        fmls    v0.4s, v2.4s, v1.4s
        ld1r    {v1.4s}, [x9], #4               // ln2, low part
        fmls    v0.4s, v2.4s, v1.4s             // r = x - k ln2
        ld1r    {v3.4s}, [x9], #4               // p = c6
        mov     w10, #6
1:      ld1r    {v4.4s}, [x9], #4               // p = p r + c
        fmla    v4.4s, v3.4s, v0.4s
        mov     v3.16b, v4.16b
        subs    w10, w10, #1
        b.ne    1b
        fcvtns  v2.4s, v2.4s
        ld1r    {v1.4s}, [x9]                   // 127
        add     v2.4s, v2.4s, v1.4s
        shl     v2.4s, v2.4s, #23               // 2^k as a float
        fmul    v0.4s, v3.4s, v2.4s
        and     v0.16b, v0.16b, v5.16b
        ret

// expf1: s0 = exp(s0). Same clobbers as expf4.
expf1:
        dup     v0.4s, v0.s[0]
        b       expf4

// ----------------------------------------------------------------------------
// poly64: d3 = Horner polynomial in d2.   Clobbers x9, w10, d4.
// x9 = coefficients, highest first, w10 = degree. Leaves x9 after the last.
// ----------------------------------------------------------------------------
poly64:
        ldr     d3, [x9], #8
1:      ldr     d4, [x9], #8
        fmadd   d3, d3, d2, d4
        subs    w10, w10, #1
        b.ne    1b
        ret

// ----------------------------------------------------------------------------
// sincos64: d0 = sin(d0), d1 = cos(d0).   Clobbers x9-x12, v2-v5.
// Reduction by pi/2 in two parts, then degree-11 and degree-10 polynomials.
// ----------------------------------------------------------------------------
sincos64:
        mov     x12, x30
        ldr     d1, k_2_pi
        fmul    d1, d0, d1
        frintn  d1, d1                          // quadrant count
        fcvtns  x11, d1                         // as x86 cvtsd2si: too large
        cmn     x11, #1                         // gives INT64_MIN, not MAX
        cinc    x11, x11, vs
        ldr     d2, k_pio2_hi
        fmsub   d0, d1, d2, d0
        ldr     d2, k_pio2_lo
        fmsub   d0, d1, d2, d0                  // r
        fmul    d2, d0, d0
        adr     x9, k_sin
        mov     w10, #5
        bl      poly64
        fmul    d5, d3, d0                      // sin r
        mov     w10, #5
        bl      poly64                          // d3 = cos r; k_cos follows k_sin
        tbz     x11, #0, 1f                     // odd quadrant: (s, c) -> (c, -s)
        fmov    d4, d5
        fmov    d5, d3
        fneg    d3, d4
1:      tbz     x11, #1, 2f                     // quadrants 2, 3: negate both
        fneg    d5, d5
        fneg    d3, d3
2:      fmov    d0, d5
        fmov    d1, d3
        ret     x12

// ----------------------------------------------------------------------------
// log64: d0 = ln(d0), d0 > 0.             Clobbers x9-x12, v1-v4.
// x = m 2^e with m in [sqrt(1/2), sqrt 2); ln m = 2u(1 + u^2/3 + .. + u^12/13),
// u = (m - 1)/(m + 1).
// ----------------------------------------------------------------------------
log64:
        mov     x12, x30
        fmov    x9, d0
        ubfx    x11, x9, #52, #11
        sub     x11, x11, #1023                 // e
        and     x9, x9, #0x000fffffffffffff
        orr     x9, x9, #0x3ff0000000000000
        fmov    d0, x9                          // m in [1, 2)
        ldr     d1, k_sqrt2
        fcmp    d0, d1
        b.lt    1f
        fmov    d1, #0.5
        fmul    d0, d0, d1
        add     x11, x11, #1
1:      fmov    d1, #1.0
        fsub    d2, d0, d1
        fadd    d3, d0, d1
        fdiv    d0, d2, d3                      // u
        fmul    d2, d0, d0
        adr     x9, k_log
        mov     w10, #6
        bl      poly64
        fmul    d3, d3, d0
        fadd    d3, d3, d3                      // ln m
        scvtf   d4, x11
        ldr     d1, k_ln2
        fmadd   d0, d4, d1, d3
        ret     x12

// ----------------------------------------------------------------------------
// exp64: d0 = exp(d0).                    Clobbers x9-x12, v1-v4.
// Reduction by ln 2, degree-10 polynomial, scale by 2^k.
// ----------------------------------------------------------------------------
exp64:
        mov     x12, x30
        ldr     d1, k_log2e
        fmul    d1, d0, d1
        frintn  d1, d1                          // k
        fcvtns  x11, d1                         // as x86 cvtsd2si: too large
        cmn     x11, #1                         // gives INT64_MIN, not MAX
        cinc    x11, x11, vs
        ldr     d2, k_ln2
        fmsub   d0, d1, d2, d0
        movi    d2, #0                          // upstream's low part of ln2 is 0.0
        fmsub   d2, d1, d2, d0                  // r
        adr     x9, k_exp
        mov     w10, #10
        bl      poly64
        add     x11, x11, #1023
        lsl     x11, x11, #52
        fmov    d2, x11                         // 2^k
        fmul    d0, d3, d2
        // Input near DBL_MAX gives inf * 0 above: the default NaN, which is
        // negative on x86 and positive here. Match x86.
        fmov    x9, d0
        mov     x10, #0x7ff8000000000000
        cmp     x9, x10
        b.ne    1f
        fneg    d0, d0
1:      ret     x12

// ----------------------------------------------------------------------------
// void rope_init(double *out, u64 head_dim, float theta)
// out[i] = exp(-ln(theta) 2i / head_dim), i < head_dim / 2
// ----------------------------------------------------------------------------
fn rope_init
        push2   x29, x30
        fcvt    d0, s0
        bl      log64
        scvtf   d1, x1
        fdiv    d0, d0, d1
        fneg    d16, d0                         // -ln(theta) / head_dim
        lsr     x13, x1, #1
        mov     x14, #0
1:      cmp     x14, x13
        b.hs    2f
        lsl     x15, x14, #1
        scvtf   d0, x15
        fmul    d0, d0, d16
        bl      exp64
        str     d0, [x0, x14, lsl #3]
        add     x14, x14, #1
        b       1b
2:      pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// void rope_cs(float *cos, float *sin, const double *inv_freq,
//              u64 half_dim, u64 pos)
// cos[i], sin[i] of pos * inv_freq[i]
// ----------------------------------------------------------------------------
fn rope_cs
        push2   x29, x30
        scvtf   d16, x4
        mov     x13, #0
1:      cmp     x13, x3
        b.hs    2f
        ldr     d0, [x2, x13, lsl #3]
        fmul    d0, d16, d0
        bl      sincos64
        fcvt    s0, d0
        fcvt    s1, d1
        str     s0, [x1, x13, lsl #2]
        str     s1, [x0, x13, lsl #2]
        add     x13, x13, #1
        b       1b
2:      pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// void rope_apply(float *vec, const float *cos, const float *sin,
//                 u64 n_heads, u64 head_dim)
// Split-half rotation of each head: with a, b the two halves,
//   a' = a cos - b sin,  b' = b cos + a sin
// ----------------------------------------------------------------------------
fn rope_apply
        lsl     x9, x4, #1                      // bytes in half a head
1:      cbz     x3, 4f
        add     x10, x0, x9                     // second half
        mov     x11, #0
2:      cmp     x11, x9
        b.hs    3f
        ldr     q0, [x0, x11]
        ldr     q1, [x10, x11]
        ldr     q2, [x1, x11]
        ldr     q3, [x2, x11]
        fmul    v4.4s, v0.4s, v2.4s
        fmls    v4.4s, v1.4s, v3.4s
        fmul    v5.4s, v1.4s, v2.4s
        fmla    v5.4s, v0.4s, v3.4s
        str     q4, [x0, x11]
        str     q5, [x10, x11]
        add     x11, x11, #16
        b       2b
3:      add     x0, x10, x9
        sub     x3, x3, #1
        b       1b
4:      ret

// ----------------------------------------------------------------------------
// void rmsnorm(float *out, const float *x, const float *w, u64 n, float eps)
// out = x w / sqrt(mean(x^2) + eps)
// The sum of squares runs in four 8-lane accumulators, as upstream:
// (v16,v17) (v18,v19) (v20,v21) (v22,v23), low lanes first.
// ----------------------------------------------------------------------------
fn rmsnorm
        fmov    s24, s0
        .irp    r, 16, 17, 18, 19, 20, 21, 22, 23
        movi    v\r\().2d, #0
        .endr
        mov     x9, x1
        add     x10, x1, x3, lsl #2
1:      cmp     x9, x10
        b.hs    2f
        ldp     q0, q1, [x9], #32
        fmla    v16.4s, v0.4s, v0.4s
        fmla    v17.4s, v1.4s, v1.4s
        ldp     q0, q1, [x9], #32
        fmla    v18.4s, v0.4s, v0.4s
        fmla    v19.4s, v1.4s, v1.4s
        ldp     q0, q1, [x9], #32
        fmla    v20.4s, v0.4s, v0.4s
        fmla    v21.4s, v1.4s, v1.4s
        ldp     q0, q1, [x9], #32
        fmla    v22.4s, v0.4s, v0.4s
        fmla    v23.4s, v1.4s, v1.4s
        b       1b
2:      fadd    v16.4s, v16.4s, v18.4s          // (a0 + a1) + (a2 + a3)
        fadd    v17.4s, v17.4s, v19.4s
        fadd    v20.4s, v20.4s, v22.4s
        fadd    v21.4s, v21.4s, v23.4s
        fadd    v16.4s, v16.4s, v20.4s
        fadd    v17.4s, v17.4s, v21.4s
        fadd    v16.4s, v16.4s, v17.4s          // low + high lanes
        faddp   v16.4s, v16.4s, v16.4s
        faddp   s16, v16.2s
        scvtf   s2, x3
        fdiv    s1, s16, s2
        fadd    s1, s1, s24
        fsqrt   s1, s1
        fmov    s2, #1.0
        fdiv    s1, s2, s1                      // 1 / rms
        cbz     x3, 4f
3:      ldr     q2, [x1], #16
        ldr     q3, [x2], #16
        fmul    v2.4s, v2.4s, v1.s[0]
        fmul    v2.4s, v2.4s, v3.4s
        str     q2, [x0], #16
        subs    x3, x3, #4
        b.ne    3b
4:      ret

// ----------------------------------------------------------------------------
// void softmax(float *x, u64 n)
// Sums exp(x - max) eight lanes at a time, v17 the low four and v18 the high
// four, then the remaining elements one by one, as upstream.
// ----------------------------------------------------------------------------
fn softmax
        push2   x29, x30
        ldr     s16, [x0]
        mov     x11, #1
1:      cmp     x11, x1
        b.hs    2f
        ldr     s1, [x0, x11, lsl #2]
        fcmp    s16, s1
        fcsel   s16, s16, s1, gt                // max, x86 maxss operand order
        add     x11, x11, #1
        b       1b
2:      dup     v16.4s, v16.s[0]
        movi    v17.2d, #0
        movi    v18.2d, #0
        mov     x11, #0
        mov     x12, x0
3:      add     x13, x11, #8
        cmp     x13, x1
        b.hi    4f
        ldr     q0, [x12]
        fsub    v0.4s, v0.4s, v16.4s
        bl      expf4
        str     q0, [x12], #16
        fadd    v17.4s, v17.4s, v0.4s
        ldr     q0, [x12]
        fsub    v0.4s, v0.4s, v16.4s
        bl      expf4
        str     q0, [x12], #16
        fadd    v18.4s, v18.4s, v0.4s
        mov     x11, x13
        b       3b
4:      fadd    v17.4s, v17.4s, v18.4s
        faddp   v17.4s, v17.4s, v17.4s
        faddp   s17, v17.2s
5:      cmp     x11, x1
        b.hs    6f
        ldr     s0, [x12]
        fsub    s0, s0, s16
        bl      expf1
        str     s0, [x12], #4
        fadd    s17, s17, s0
        add     x11, x11, #1
        b       5b
6:      fmov    s0, #1.0
        fdiv    s17, s0, s17                    // 1 / sum
        mov     x12, x0
        mov     x11, x1
7:      subs    x11, x11, #4
        b.lo    8f
        ldr     q0, [x12]
        fmul    v0.4s, v0.4s, v17.s[0]
        str     q0, [x12], #16
        b       7b
8:      adds    x11, x11, #4
        b.eq    10f
9:      ldr     s0, [x12]
        fmul    s0, s0, s17
        str     s0, [x12], #4
        subs    x11, x11, #1
        b.ne    9b
10:     pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// void silu_mul(float *gate, const float *up, u64 n)
// gate = silu(gate) * up, without overflow: with e = exp(-|x|),
//   silu(x) = (x < 0 ? e : 1) x / (1 + e)
// ----------------------------------------------------------------------------
fn silu_mul
        cbz     x2, 2f
        push2   x29, x30
        fmov    v19.4s, #1.0
1:      ldr     q20, [x0]
        fabs    v0.4s, v20.4s
        fneg    v0.4s, v0.4s
        bl      expf4
        cmlt    v2.4s, v20.4s, #0               // sign bit of x
        bsl     v2.16b, v0.16b, v19.16b
        fadd    v0.4s, v0.4s, v19.4s
        fmul    v2.4s, v2.4s, v20.4s
        fdiv    v2.4s, v2.4s, v0.4s
        ldr     q3, [x1], #16
        fmul    v2.4s, v2.4s, v3.4s
        str     q2, [x0], #16
        subs    x2, x2, #4
        b.ne    1b
        pop2    x29, x30
2:      ret

// ----------------------------------------------------------------------------
// void vec_add(float *dst, const float *src, u64 n)        dst += src
// ----------------------------------------------------------------------------
fn vec_add
        cbz     x2, 2f
1:      ldp     q0, q1, [x0]
        ldp     q2, q3, [x1], #32
        fadd    v0.4s, v0.4s, v2.4s
        fadd    v1.4s, v1.4s, v3.4s
        stp     q0, q1, [x0], #32
        subs    x2, x2, #8
        b.ne    1b
2:      ret

// ----------------------------------------------------------------------------
// u64 argmax(const float *x, u64 n)
// Upstream's scan, kept exactly so that ties and NaN resolve the same way:
// eight running maxima, lane i over x[i], x[i+8], .. with a strict compare,
// then the lanes reduced in order, an equal value winning only with a
// smaller index. The last n mod 8 elements are compared one by one.
// ----------------------------------------------------------------------------
fn argmax
        mov     x9, #0                          // best index
        ldr     s0, [x0]                        // best value
        mov     x10, #1
        cmp     x1, #8
        b.lo    6f
        sub     sp, sp, #64                     // 8 values, 8 indices
        ldp     q0, q1, [x0]
        ldr     q2, k_iota4
        movi    v4.4s, #4
        add     v3.4s, v2.4s, v4.4s             // indices 0..7 in (v2, v3)
        movi    v4.4s, #8
        add     v5.4s, v2.4s, v4.4s             // indices of the next eight
        add     v6.4s, v3.4s, v4.4s
        mov     x10, #8
        and     x11, x1, #~7
1:      cmp     x10, x11
        b.hs    2f
        add     x12, x0, x10, lsl #2
        ldp     q16, q17, [x12]
        fcmgt   v18.4s, v16.4s, v0.4s
        fcmgt   v19.4s, v17.4s, v1.4s
        bit     v0.16b, v16.16b, v18.16b
        bit     v1.16b, v17.16b, v19.16b
        bit     v2.16b, v5.16b, v18.16b
        bit     v3.16b, v6.16b, v19.16b
        add     v5.4s, v5.4s, v4.4s
        add     v6.4s, v6.4s, v4.4s
        add     x10, x10, #8
        b       1b
2:      stp     q0, q1, [sp]
        stp     q2, q3, [sp, #32]
        ldr     s0, [sp]
        ldr     w9, [sp, #32]
        mov     x12, #1
3:      ldr     s1, [sp, x12, lsl #2]
        add     x13, sp, #32
        ldr     w13, [x13, x12, lsl #2]
        fcmp    s1, s0
        b.gt    4f
        b.lt    5f                              // less, or unordered
        cmp     x13, x9
        b.hs    5f
4:      fmov    s0, s1
        mov     x9, x13
5:      add     x12, x12, #1
        cmp     x12, #8
        b.lo    3b
        add     sp, sp, #64
6:      cmp     x10, x1                         // one by one from x10
        b.hs    8f
        ldr     s1, [x0, x10, lsl #2]
        fcmp    s1, s0
        b.le    7f                              // not greater, or unordered
        fmov    s0, s1
        mov     x9, x10
7:      add     x10, x10, #1
        b       6b
8:      mov     x0, x9
        ret

// ----------------------------------------------------------------------------
// u64 sample_top_p(const float *logits, float *probs, u64 vocab,
//                  float temp, float topp, u64 *rng)
// probs = softmax(logits / temp). Draws u in [0, 1) from xorshift64*, then
// walks the cumulative sum of the tokens whose probability is at least
// max_p (1 - topp); with 1 - topp <= 1e-5, of all tokens.
// ----------------------------------------------------------------------------
fn sample_top_p
        push2   x29, x30
        fmov    s20, s1                         // topp
        mov     x14, x1                         // probs
        mov     x15, x2                         // vocab
        fmov    s2, #1.0
        fdiv    s2, s2, s0                      // 1 / temp
        mov     x9, #0
1:      cmp     x9, x15
        b.hs    2f
        ldr     s3, [x0, x9, lsl #2]
        fmul    s3, s3, s2
        str     s3, [x14, x9, lsl #2]
        add     x9, x9, #1
        b       1b
2:      mov     x0, x14
        mov     x1, x15
        bl      softmax

        ldr     x9, [x3]                        // xorshift64*
        eor     x9, x9, x9, lsr #12
        eor     x9, x9, x9, lsl #25
        eor     x9, x9, x9, lsr #27
        str     x9, [x3]
        ldr     x10, k_xorshift
        mul     x9, x9, x10
        lsr     x9, x9, #40
        ucvtf   s0, w9, #24                     // u = top 24 bits / 2^24

        fmov    s5, #1.0
        fsub    s5, s5, s20                     // 1 - topp
        movi    d6, #0                          // running sum
        mov     x0, #0
        ldr     s1, k_1e_5
        fcmp    s5, s1
        b.le    7f                              // also when unordered

        ldr     s3, [x14]                       // max probability
        mov     x9, #1
3:      cmp     x9, x15
        b.hs    4f
        ldr     s1, [x14, x9, lsl #2]
        fcmp    s3, s1
        fcsel   s3, s3, s1, gt
        add     x9, x9, #1
        b       3b
4:      fmul    s3, s3, s5                      // threshold
        mov     x9, #0
5:      cmp     x9, x15                         // sum of the kept tokens
        b.hs    6f
        ldr     s7, [x14, x9, lsl #2]
        add     x9, x9, #1
        fcmp    s7, s3
        b.lt    5b
        fadd    s6, s6, s7
        b       5b
6:      fmul    s0, s0, s6                      // target
        movi    d6, #0
        mov     x10, #0                         // last kept token
61:     cmp     x0, x15
        b.hs    63f
        ldr     s7, [x14, x0, lsl #2]
        fcmp    s7, s3
        b.lt    62f
        mov     x10, x0
        fadd    s6, s6, s7
        fcmp    s6, s0
        b.ge    9f
62:     add     x0, x0, #1
        b       61b
63:     mov     x0, x10
        b       9f

7:      cmp     x0, x15                         // all tokens
        b.hs    8f
        ldr     s7, [x14, x0, lsl #2]
        fadd    s6, s6, s7
        fcmp    s6, s0
        b.ge    9f
        add     x0, x0, #1
        b       7b
8:      sub     x0, x15, #1
9:      pop2    x29, x30
        ret

// ============================================================================
// Constants: upstream's bit patterns. Tables are in the order they are read.
// ============================================================================
        .section .rodata
        .balign 8
k_xorshift:     .quad   0x2545f4914f6cdd1d
k_sqrt2:        .quad   0x3ff6a09e667f3bcd
k_ln2:          .quad   0x3fe62e42fefa39ef
k_log2e:        .quad   0x3ff71547652b82fe
k_2_pi:         .quad   0x3fe45f306dc9c883
k_pio2_hi:      .quad   0x3ff921fb54400000
k_pio2_lo:      .quad   0x3dd0b4611a626331
k_sin:          .quad   0xbe5ae64567f542dc      // -1/11!
                .quad   0x3ec71de3a556c736      //  1/9!
                .quad   0xbf2a01a01a01a01a      // -1/7!
                .quad   0x3f81111111111111      //  1/5!
                .quad   0xbfc5555555555555      // -1/3!
                .quad   0x3ff0000000000000
k_cos:          .quad   0xbe927e4fb7789f71      // -1/10!
                .quad   0x3efa01a01a01a01a      //  1/8!
                .quad   0xbf56c16c16c16c17      // -1/6!
                .quad   0x3fa5555555555555      //  1/4!
                .quad   0xbfe0000000000000      // -1/2!
                .quad   0x3ff0000000000000
k_log:          .quad   0x3fb3b13b13b13b14      // 1/13
                .quad   0x3fb745d1745d1746      // 1/11
                .quad   0x3fbc71c71c71c71c      // 1/9
                .quad   0x3fc2492492492492      // 1/7
                .quad   0x3fc999999999999a      // 1/5
                .quad   0x3fd5555555555555      // 1/3
                .quad   0x3ff0000000000000
k_exp:          .quad   0x3e927e4fb7789f71      // 1/10!
                .quad   0x3ec71de3a556c736      // 1/9!
                .quad   0x3efa01a01a01a01a      // 1/8!
                .quad   0x3f2a01a01a01a01a      // 1/7!
                .quad   0x3f56c16c16c16c17      // 1/6!
                .quad   0x3f81111111111111      // 1/5!
                .quad   0x3fa5555555555555      // 1/4!
                .quad   0x3fc5555555555555      // 1/3!
                .quad   0x3fe0000000000000      // 1/2!
                .quad   0x3ff0000000000000
                .quad   0x3ff0000000000000
k_iota4:        .word   0, 1, 2, 3
k_expf:         .word   0xc2aeac50              // -87.3365447504
                .word   0x42b0c0a5              //  88.3762626647949
                .word   0x3fb8aa3b              // log2(e)
                .word   0x3f318000              // ln2, high part
                .word   0xb95e8083              // ln2, low part
                .word   0x3ab60b61              // 1/6!
                .word   0x3c088889              // 1/5!
                .word   0x3d2aaaab              // 1/4!
                .word   0x3e2aaaab              // 1/3!
                .word   0x3f000000              // 1/2!
                .word   0x3f800000
                .word   0x3f800000
                .word   127
k_1e_5:         .word   0x3727c5ac
