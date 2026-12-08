// ============================================================================
// engine/transformer.s -- Qwen3 forward pass on an .asmbin v2 model.
//
// Exported (AAPCS64):
//   u64  model_init(const void *model, u64 bytes, u64 max_seq)
//                  bind the model where it lies and allocate every buffer.
//                  max_seq 0 takes the model's own limit. Returns 0, or 1 if
//                  this is not a complete .asmbin v2 Qwen3 Q8_0 model.
//   void forward(u64 token, u64 pos, u64 want_logits)
//                  run one token at position pos through every layer, adding
//                  it to the KV cache; with want_logits, fill CTX_LOGITS.
//   u64  forward_n(const u32 *tokens, u64 n, u64 pos, u64 want_logits)
//                  the same for the first min(n, BATCH) of n tokens at pos
//                  and up, reading each matrix once for all of them.
//                  Returns how many it took; CTX_LOGITS is filled, for the
//                  last one, only when it took all n. Each token's result is
//                  what forward gives.
//   void attn_range(u64 kv_base, u64 pos, u64 g0, u64 g1)
//                  attention for kv heads g0 <= g < g1 of the current layer,
//                  each with the query heads that read it. Called through
//                  par_attn, on any core.
//   g_ctx          the context struct (engine/constants.inc)
//
// Imports, all plain functions (docs/DESIGN.md, section 4):
//   void *arena_alloc(u64 bytes)          64-byte aligned, never freed
//   void  par_matmul(const void *W, const float *x, float *out, u64 M, u64 K,
//                    u64 n, u64 stride)
//   void  par_attn(u64 kv_base, u64 pos, u64 n_kv_heads)
//   void  par_silu(float *gate, const float *up, u64 n)
//
// One layer, as upstream:
//   xb = rmsnorm(x)                 q|k|v = W_qkv xb         (one matmul)
//   rmsnorm each head of q and k    rotate q and k by position
//   append k, v to the cache        att = attention over the cache
//   x += W_o att                    xb = rmsnorm(x)
//   gate|up = W_gu xb               x += W_down (silu(gate) * up)
//
// A layer in the file is four norm vectors (input [dim], q [head_dim],
// k [head_dim], post [dim]) and then, each starting on a 64-byte boundary,
// the matrices q, k, v, o, gate, up, down. q|k|v and gate|up are adjacent in
// the file and in the buffers, so each group is one matmul.
//
// The cache is [layer][kv head][position][head_dim] floats, K and V apart.
//
// Origin: alesha-pro/llm.asm shared/transformer.asm (FAST_Q8=1, bare-metal
// model_init), MIT, with jpr5/llm.asm aarch64/transformer.s @251f38d
// consulted for the A64 forms. Rewritten here for one model format: the
// layer is walked with a cursor instead of a pointer table, the header check
// is one test, buffers come from arena_alloc, and the scale and group ratio
// of attention are derived where they are used. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .ifndef RQ_MIN_N
        .equ    RQ_MIN_N, 1                     // LAB: batches of at least this go row-scaled
        .endif
        .ifndef HEAD2
        .equ    HEAD2, 1                        // LAB: a greedy pick's logits in two stages (engine/head2.s)
        .endif

        .bss
        .balign 16
        .global g_rqtab
g_rqtab:        .space  16                      // the table, and the next matmul's number
        .text

// ----------------------------------------------------------------------------
// u64 model_init(const void *model, u64 bytes, u64 max_seq)
// ----------------------------------------------------------------------------
fn model_init
        push2   x29, x30
        push2   x19, x20
        push2   x21, x22
        push2   x23, x24
        mov     x19, x0
        mov     x21, x2
        mov     x0, #1
        cmp     x1, #ASMBIN_HEADER
        b.lo    9f
        ldp     w9, w10, [x19, #HDR_MAGIC]
        ldr     w11, k_magic
        cmp     w9, w11
        ccmp    w10, #ASMBIN_VERSION, #0, eq
        ldr     w9, [x19, #HDR_FLAGS]
        ccmp    w9, #ASMBIN_FLAGS, #0, eq
        ldr     x9, [x19, #HDR_FILE_SIZE]
        ccmp    x9, x1, #2, eq                  // all of it must be here
        b.hi    9f
        ldr     w9, [x19, #HDR_HT_MASK]
        mov     w10, #HT_MASK
        ldr     x11, [x19, #HDR_OFF_LM_HEAD]
        cmp     w9, w10
        ccmp    x11, #0, #0, eq
        b.ne    9f

        adrl    x20, g_ctx
        add     x11, x19, #HDR_DIM
        mov     x9, #0
1:      ldr     w10, [x11, x9, lsl #2]          // the eight shape fields
        str     x10, [x20, x9, lsl #3]
        add     x9, x9, #1
        cmp     x9, #8
        b.lo    1b
        cbz     x21, 2f                         // context limit
        cmp     x21, x10
        csel    x10, x21, x10, lo
        str     x10, [x20, #CTX_MAX_SEQ]
2:      ldp     x9, x10, [x20, #CTX_N_HEADS]
        ldr     x11, [x20, #CTX_HEAD_DIM]
        mul     x9, x9, x11
        mul     x10, x10, x11
        stp     x9, x10, [x20, #CTX_Q_DIM]
        ldp     w9, w10, [x19, #HDR_EOS_1]
        stp     x9, x10, [x20, #CTX_EOS_1]
        ldr     x9, [x19, #HDR_RMS_EPS]         // eps and theta together
        str     x9, [x20, #CTX_RMS_EPS]
        ldr     x9, [x19, #HDR_LAYER_STRIDE]
        str     x9, [x20, #CTX_LAYER_STRIDE]

        ldr     x9, [x19, #HDR_OFF_TOKENIZER]
        add     x9, x9, x19
        add     x11, x20, #CTX_B2T
        mov     x12, #0
3:      ldr     x10, [x9, x12, lsl #3]          // the four tokenizer tables
        add     x10, x10, x9
        str     x10, [x11, x12, lsl #3]
        add     x12, x12, #1
        cmp     x12, #4
        b.lo    3b
        ldp     x9, x10, [x19, #HDR_OFF_EMBED]
        add     x9, x9, x19
        add     x10, x10, x19
        stp     x9, x10, [x20, #CTX_EMB]
        ldr     x9, [x19, #HDR_OFF_FINAL_NORM]
        add     x9, x9, x19
        str     x9, [x20, #CTX_FINAL_NORM]

        // Buffers, in the order of the CTX_ slots. x22 walks the slots. First
        // one token's nine, as offsets into its row, x23 the row's size so far.
        add     x22, x20, #CTX_X
        mov     x23, #0
        ldr     x19, [x20, #CTX_DIM]
        lsl     x0, x19, #2
        bl      carve                           // x
        lsl     x0, x19, #2
        bl      carve                           // xb
        ldp     x19, x21, [x20, #CTX_Q_DIM]     // q_dim, kv_dim
        add     x0, x19, x21, lsl #1
        lsl     x0, x0, #2
        bl      carve                           // q, with k and v behind it
        add     x0, x0, x19, lsl #2
        add     x9, x0, x21, lsl #2
        stp     x0, x9, [x22], #16
        lsl     x0, x19, #2
        bl      carve                           // att_out
        ldr     x9, [x20, #CTX_N_HEADS]
        ldr     x21, [x20, #CTX_MAX_SEQ]
        mul     x0, x9, x21
        lsl     x0, x0, #2
        bl      carve                           // att_scr
        ldr     x19, [x20, #CTX_HIDDEN]
        lsl     x0, x19, #3
        bl      carve                           // gate, with up behind it
        add     x0, x0, x19, lsl #2
        str     x0, [x22], #8
        str     x23, [x20, #CTX_ROW]            // then BATCH rows, and the nine
        mov     x9, #BATCH                      // point into the first
        mul     x0, x23, x9
        bl      arena_alloc
        add     x9, x20, #CTX_X
21:     ldr     x10, [x9]
        add     x10, x10, x0
        str     x10, [x9], #8
        cmp     x9, x22
        b.lo    21b
        ldr     x19, [x20, #CTX_VOCAB]
        lsl     x0, x19, #2
        bl      alloc                           // logits
        lsl     x0, x19, #2
        bl      alloc                           // probs
        ldr     x19, [x20, #CTX_HEAD_DIM]
        lsl     x0, x19, #2
        bl      alloc                           // inv_freq
        lsl     x0, x19, #1
        bl      alloc                           // cos
        lsl     x0, x19, #1
        bl      alloc                           // sin
        mov     x0, #MAX_TOKENS * 4
        bl      alloc                           // prompt
        mov     x0, #MAX_TOKENS * 4
        bl      alloc                           // gen
        ldr     x9, [x20, #CTX_N_LAYERS]
        ldr     x10, [x20, #CTX_KV_DIM]
        mul     x19, x9, x21
        mul     x19, x19, x10
        lsl     x19, x19, #2
        mov     x0, x19
        bl      alloc                           // k cache
        mov     x0, x19
        bl      alloc                           // v cache

        ldr     x0, [x20, #CTX_INV_FREQ]
        ldr     x1, [x20, #CTX_HEAD_DIM]
        ldr     s0, [x20, #CTX_ROPE_THETA]
        bl      rope_init
        .if     RQ_MIN_N <= BATCH               // LAB: no batch goes row-scaled otherwise
        bl      rowq_init
        .endif
        .if     HEAD2                           // LAB: the output layer's coarse copy
        ldr     x0, [x20, #CTX_VOCAB]
        ldr     x1, [x20, #CTX_DIM]
        bl      head2_size
        bl      arena_alloc
        mov     x4, x0
        ldr     x0, [x20, #CTX_EMB]
        ldr     x1, [x20, #CTX_FINAL_NORM]
        ldr     x2, [x20, #CTX_VOCAB]
        ldr     x3, [x20, #CTX_DIM]
        bl      head2_init
        bl      par_head2_rows
        .endif
        mov     x0, #0
9:      pop2    x23, x24
        pop2    x21, x22
        pop2    x19, x20
        pop2    x29, x30
        ret

// LAB rowq_init: every layer's four matrices again, row-scaled (engine/rowq.s).
// g_rqtab points at [layer][4] { weights, row scales }.
rowq_init:
        stp     x29, x30, [sp, #-80]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        adrl    x19, g_ctx
        ldr     x9, [x19, #CTX_N_LAYERS]
        lsl     x0, x9, #6
        bl      arena_alloc
        adrl    x9, g_rqtab
        str     x0, [x9]
        mov     x20, x0
        mov     x21, #0
1:      ldr     x9, [x19, #CTX_N_LAYERS]
        cmp     x21, x9
        b.hs    9f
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
2:      ldr     x11, [x19, #CTX_DIM]
        ldp     x12, x13, [x19, #CTX_Q_DIM]
        ldr     x14, [x19, #CTX_HIDDEN]
        cmp     x25, #1
        b.eq    21f
        b.hi    22f
        add     x23, x12, x13, lsl #1           // q|k|v
        mov     x24, x11
        b       25f
21:     mov     x23, x11                        // o
        mov     x24, x12
        b       25f
22:     cmp     x25, #3
        b.eq    23f
        lsl     x23, x14, #1                    // gate|up
        mov     x24, x11
        b       25f
23:     mov     x23, x11                        // down
        mov     x24, x14
25:     mul     x0, x23, x24
        add     x0, x0, #0x10000
        bl      arena_alloc
        add     x0, x0, #0xf, lsl #12           // on a 64 KiB boundary
        add     x0, x0, #0xfff
        and     x26, x0, #~0xffff
        lsl     x0, x23, #2
        bl      arena_alloc
        stp     x26, x0, [x20], #16
        mov     x2, x0
        mov     x1, x26
        mov     x0, x22
        mov     x3, x23
        mov     x4, x24
        bl      rowq_convert
        add     x9, x24, x24, lsr #4
        madd    x22, x23, x9, x22
        add     x22, x22, #63
        and     x22, x22, #~63
        add     x25, x25, #1
        cmp     x25, #4
        b.lo    2b
        add     x21, x21, #1
        b       1b
9:
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #80
        ret

// carve: x0 = bytes, next in the row. Stores its offset in the slot at x22
// and steps x22 on; returns the offset in x0.
carve:  str     x23, [x22], #8
        mov     x9, x23
        add     x23, x23, x0
        add     x23, x23, #63
        and     x23, x23, #~63
        mov     x0, x9
        ret

// alloc: x0 = bytes. Stores the buffer in the slot at x22 and steps x22 on;
// returns the buffer in x0.
alloc:  push2   x29, x30
        bl      arena_alloc
        str     x0, [x22], #8
        pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// void forward(u64 token, u64 pos, u64 want_logits)
// ----------------------------------------------------------------------------
fn forward
        stp     x29, x30, [sp, #-32]!
        str     w0, [sp, #16]
        add     x0, sp, #16
        mov     x3, x2
        mov     x2, x1
        mov     x1, #1
        bl      forward_n
        ldp     x29, x30, [sp], #32
        ret

// ----------------------------------------------------------------------------
// u64 forward_n(const u32 *tokens, u64 n, u64 pos, u64 want_logits)
// Each matrix is read once for the whole batch; everything else is done a
// token at a time, in order, on that token's own set of buffers (its row).
// A later token's k and v are in the cache before an earlier one's
// attention runs, which reads only up to its own position.
// x19 ctx, x20 position of the row in hand, x21 rows, x22 layer, x23 the
// layer's norms, x24 cursor through its matrices, x25 dim, x26 bytes in a
// head, x29 frame: the tokens at F_TOKENS, want_logits at F_WANT.
// ----------------------------------------------------------------------------
        .equ    F_TOKENS, 96                    // less 4 pos: indexed by position
        .equ    F_WANT, 104

fn forward_n
        stp     x29, x30, [sp, #-112]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x29, sp
        adrl    x19, g_ctx
        mov     x20, x2
        add     x9, x1, #BATCH - 1              // LAB: the batches to go are about
        mov     x10, #BATCH                     // one size
        udiv    x9, x9, x10
        add     x21, x1, x9
        sub     x21, x21, #1
        udiv    x21, x21, x9
        cmp     x1, x21
        csel    x3, x3, xzr, ls                 // logits only if this is the last batch
        sub     x0, x0, x20, lsl #2
        stp     x0, x3, [x29, #F_TOKENS]
        ldr     x25, [x19, #CTX_DIM]
        ldr     x26, [x19, #CTX_HEAD_DIM]
        lsl     x26, x26, #2
        adrl    x9, g_rqtab
        str     xzr, [x9, #8]
        adr     x9, r_embed
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #4
        bl      npu_mark
77:
        .endif

        mov     x22, #0
1:      ldr     x9, [x19, #CTX_N_LAYERS]
        cmp     x22, x9
        b.hs    4f
        ldr     x9, [x19, #CTX_LAYER_STRIDE]
        ldr     x10, [x19, #CTX_LAYERS]
        madd    x23, x22, x9, x10
        add     x24, x23, x25, lsl #3           // matrices follow the four norms
        add     x24, x24, x26, lsl #1
        add     x24, x24, #63
        and     x24, x24, #~63

        adr     x9, r_norm_in
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #5
        bl      npu_mark
77:
        .endif
        ldr     x1, [x19, #CTX_XB]              // q|k|v = W xb
        ldr     x2, [x19, #CTX_Q]
        ldp     x3, x9, [x19, #CTX_Q_DIM]
        add     x3, x3, x9, lsl #1
        mov     x4, x25
        bl      matmul
        adr     x9, r_qk
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #6
        bl      npu_mark
77:
        .endif
        adr     x9, r_attn
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #7
        bl      npu_mark
77:
        .endif
        ldr     x1, [x19, #CTX_ATT_OUT]         // x += W_o att_out
        ldr     x3, [x19, #CTX_DIM]
        ldr     x4, [x19, #CTX_Q_DIM]
        bl      matmul_add

        adr     x9, r_norm_post
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #8
        bl      npu_mark
77:
        .endif
        ldr     x1, [x19, #CTX_XB]              // gate|up = W xb
        ldr     x2, [x19, #CTX_GATE]
        ldr     x3, [x19, #CTX_HIDDEN]
        lsl     x3, x3, #1
        mov     x4, x25
        bl      matmul
        adr     x9, r_silu
        bl      each
        .ifdef  PROF
        cmp     x21, #RQ_MIN_N
        b.lo    77f
        mov     x0, #9
        bl      npu_mark
77:
        .endif
        ldr     x1, [x19, #CTX_GATE]            // x += W_down gate
        mov     x3, x25
        ldr     x4, [x19, #CTX_HIDDEN]
        bl      matmul_add
        add     x22, x22, #1
        b       1b

4:      ldr     x9, [x29, #F_WANT]
        cbz     x9, 5f
        ldr     x27, [x19, #CTX_ROW]            // the last row's x:
        sub     x9, x21, #1                     // logits = E rmsnorm(x, final norm)
        mul     x27, x27, x9
        mov     x0, x27
        bl      shift
        ldr     x0, [x19, #CTX_X]
        mov     x1, x0
        ldr     x2, [x19, #CTX_FINAL_NORM]
        mov     x3, x25
        ldr     s0, [x19, #CTX_RMS_EPS]
        bl      rmsnorm
        .if     HEAD2
        ldr     x9, [x29, #F_WANT]              // 2: only the largest is wanted
        cmp     x9, #2
        b.ne    43f
        ldr     x0, [x19, #CTX_X]
        ldr     x1, [x19, #CTX_LOGITS]
        bl      par_head2
        b       44f
43:
        .endif
        ldr     x0, [x19, #CTX_EMB]
        ldr     x1, [x19, #CTX_X]
        ldr     x2, [x19, #CTX_LOGITS]
        ldr     x3, [x19, #CTX_VOCAB]
        mov     x4, x25
        mov     x5, #1
        mov     x6, #0
        bl      par_matmul
44:     neg     x0, x27
        bl      shift
5:      mov     x0, x21
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #112
        ret

// The helpers below belong to forward_n and use its registers.

// each: call x9 once for every row, with the context's buffers and x20 set
// for that row; then both are back at the first row.
each:   stp     x29, x30, [sp, #-32]!
        stp     x9, x21, [sp, #16]              // the routine, rows to go
1:      ldr     x9, [sp, #16]
        blr     x9
        ldr     x0, [x19, #CTX_ROW]
        bl      shift
        add     x20, x20, #1
        ldr     x9, [sp, #24]
        subs    x9, x9, #1
        str     x9, [sp, #24]
        b.ne    1b
        ldr     x0, [x19, #CTX_ROW]
        mneg    x0, x0, x21
        sub     x20, x20, x21
        ldp     x29, x30, [sp], #32
        // falls through
// shift: move the context's nine row buffers on by x0 bytes.
shift:  add     x9, x19, #CTX_X
        mov     x10, #9
1:      ldr     x11, [x9]
        add     x11, x11, x0
        str     x11, [x9], #8
        subs    x10, x10, #1
        b.ne    1b
        ret

// r_embed: x = the embedding row of the token at this position.
r_embed:
        ldr     x9, [x29, #F_TOKENS]
        ldr     w0, [x9, x20, lsl #2]
        add     x9, x25, x25, lsr #4
        ldr     x10, [x19, #CTX_EMB]
        madd    x0, x0, x9, x10
        ldr     x1, [x19, #CTX_X]
        mov     x2, x25
        b       dequant_row

// r_norm_in, r_norm_post: xb = rmsnorm(x) with the layer's input norm, and
// with its post-attention norm.
r_norm_post:
        add     x2, x23, x25, lsl #2
        add     x2, x2, x26, lsl #1
        b       norm_x
r_norm_in:
        mov     x2, x23
        // falls through
// norm_x: xb = rmsnorm(x, weights x2).
norm_x: ldp     x1, x0, [x19, #CTX_X]
        mov     x3, x25
        ldr     s0, [x19, #CTX_RMS_EPS]
        b       rmsnorm

// r_qk: norm each head of q and of k, rotate both by the position, and
// append k and v to the cache.
r_qk:   push2   x29, x30
        ldp     x0, x1, [x19, #CTX_COS]         // rotation for this position
        ldr     x2, [x19, #CTX_INV_FREQ]
        lsr     x3, x26, #3
        mov     x4, x20
        bl      rope_cs
        add     x0, x23, x25, lsl #2
        ldr     x27, [x19, #CTX_Q]
        ldr     x28, [x19, #CTX_N_HEADS]
        bl      norm_heads
        add     x0, x23, x25, lsl #2
        add     x0, x0, x26
        ldr     x28, [x19, #CTX_N_KV_HEADS]
        bl      norm_heads
        ldr     x0, [x19, #CTX_Q]               // q and k are adjacent
        ldp     x1, x2, [x19, #CTX_COS]
        ldp     x3, x9, [x19, #CTX_N_HEADS]
        add     x3, x3, x9
        lsr     x4, x26, #2
        bl      rope_apply
        bl      kv_layer
        mul     x11, x9, x26                    // bytes between kv heads
        madd    x12, x20, x26, x27
        ldp     x0, x1, [x19, #CTX_K_CACHE]
        add     x0, x0, x12
        add     x1, x1, x12
        ldp     x2, x3, [x19, #CTX_K]
        ldr     x4, [x19, #CTX_N_KV_HEADS]
2:      mov     x5, #0
3:      ldr     q0, [x2, x5]
        ldr     q1, [x3, x5]
        str     q0, [x0, x5]
        str     q1, [x1, x5]
        add     x5, x5, #16
        cmp     x5, x26
        b.lo    3b
        add     x2, x2, x26
        add     x3, x3, x26
        add     x0, x0, x11
        add     x1, x1, x11
        subs    x4, x4, #1
        b.ne    2b
        pop2    x29, x30
        ret

// r_attn: att_out = attention over the cache, up to this position.
r_attn: mov     x28, x30
        bl      kv_layer
        mov     x30, x28
        mov     x0, x27
        mov     x1, x20
        ldr     x2, [x19, #CTX_N_KV_HEADS]
        b       par_attn

// kv_layer: x27 = this layer's part of the cache, x9 = max_seq.
kv_layer:
        ldr     x9, [x19, #CTX_MAX_SEQ]
        ldr     x10, [x19, #CTX_KV_DIM]
        mul     x27, x22, x9
        mul     x27, x27, x10
        lsl     x27, x27, #2
        ret

// r_silu: gate = silu(gate) * up.
r_silu: ldp     x0, x1, [x19, #CTX_GATE]
        ldr     x2, [x19, #CTX_HIDDEN]
        b       par_silu

// r_add: x += xb.
r_add:  ldp     x0, x1, [x19, #CTX_X]
        mov     x2, x25
        b       vec_add

// matmul: for every row, out x2 = W x1 (both the first row's), W the M x K
// matrix (x3, x4) at the cursor x24, which moves on to the next matrix.
// Uses x27, x28.
matmul: mov     x8, #0
matmul_f:                                       // x8 = 1: out += W x1, if row-scaled
        push2   x29, x30
        mov     x27, x3
        mov     x28, x4
        adrl    x9, g_rqtab                     // LAB: its row-scaled copy
        ldp     x10, x11, [x9]
        add     x12, x11, #1
        str     x12, [x9, #8]
        cmp     x21, #RQ_MIN_N
        b.lo    1f
        add     x10, x10, x11, lsl #4
        ldr     x7, [x19, #CTX_ROW]
        mov     x6, x21
        mov     x5, x4
        mov     x4, x3
        mov     x3, x2
        mov     x2, x1
        ldp     x0, x1, [x10]
        cbnz    x8, 11f
        bl      par_rowq
        b       2f
11:     bl      par_rowq_add
        b       2f
1:      mov     x0, x24
        mov     x5, x21
        ldr     x6, [x19, #CTX_ROW]
        bl      par_matmul
2:
        add     x9, x28, x28, lsr #4
        madd    x24, x27, x9, x24
        add     x24, x24, #63
        and     x24, x24, #~63
        pop2    x29, x30
        ret

// matmul_add: for every row, x += W x1, through xb. Arguments as matmul,
// without x2.
matmul_add:
        push2   x29, x30
        cmp     x21, #RQ_MIN_N
        b.lo    1f
        ldr     x2, [x19, #CTX_X]               // LAB: row-scaled, straight into x
        mov     x8, #1
        bl      matmul_f
        b       2f
1:      ldr     x2, [x19, #CTX_XB]
        bl      matmul
        adr     x9, r_add
        bl      each
2:      pop2    x29, x30
        ret

// norm_heads: rmsnorm in place, weights x0, each of x28 heads starting at
// x27, which is left after the last one.
norm_heads:
        stp     x29, x30, [sp, #-32]!
        str     x0, [sp, #16]
1:      mov     x0, x27
        mov     x1, x27
        ldr     x2, [sp, #16]
        lsr     x3, x26, #2
        ldr     s0, [x19, #CTX_RMS_EPS]
        bl      rmsnorm
        add     x27, x27, x26
        subs    x28, x28, #1
        b.ne    1b
        ldp     x29, x30, [sp], #32
        ret

// ----------------------------------------------------------------------------
// void attn_range(u64 kv_base, u64 pos, u64 g0, u64 g1)
// For each kv head, and each query head that reads it (n_heads / n_kv_heads
// of them, adjacent): scores over positions 0..pos = q . k / sqrt(head_dim),
// softmax, then the output is the score-weighted sum of v. The cache is
// walked once for all of a kv head's query heads, a position at a time:
// beyond a few hundred positions a kv head's k or v no longer fits a core's
// caches, and each walk is a read from memory. Each query head has its own
// row of the score buffer and its own part of att_out, so kv heads can run
// on different cores.
// x19 ctx, x20 kv_base, x21 pos, x22 kv head, x23 g1, x24 bytes in a head,
// x25 the group's first q, then its first output, x26 cache cursor, x27 the
// group's first row of scores, x28 t, s8 scale; across dot_f32 and saxpy_f32
// x10 heads to go, x11 and x12 the head's q or output and its score, x13
// max_seq, x14 query heads to a kv head.
// ----------------------------------------------------------------------------
fn attn_range
        stp     x29, x30, [sp, #-112]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        str     d8, [sp, #96]
        adrl    x19, g_ctx
        mov     x20, x0
        mov     x21, x1
        mov     x22, x2
        mov     x23, x3
        ldr     x24, [x19, #CTX_HEAD_DIM]
        scvtf   s8, x24
        fsqrt   s8, s8
        fmov    s0, #1.0
        fdiv    s8, s0, s8
        lsl     x24, x24, #2
1:      cmp     x22, x23
        b.hs    9f
        ldr     x0, [x19, #CTX_K_CACHE]
        bl      kv_head
        ldr     x0, [x19, #CTX_Q]
        bl      group
        mov     x28, #0
2:      mov     x10, x14                        // k at this position, for each head
        mov     x11, x25
        add     x12, x27, x28, lsl #2
3:      mov     x0, x11
        mov     x1, x26
        lsr     x2, x24, #2
        bl      dot_f32
        fmul    s0, s0, s8
        str     s0, [x12]
        add     x11, x11, x24
        add     x12, x12, x13, lsl #2
        subs    x10, x10, #1
        b.ne    3b
        add     x26, x26, x24
        add     x28, x28, #1
        cmp     x28, x21
        b.ls    2b

        mov     x28, x14
        mov     x26, x27
4:      mov     x0, x26
        add     x1, x21, #1
        bl      softmax
        ldr     x13, [x19, #CTX_MAX_SEQ]
        add     x26, x26, x13, lsl #2
        subs    x28, x28, #1
        b.ne    4b

        ldr     x0, [x19, #CTX_ATT_OUT]
        bl      group
        mul     x10, x14, x24
        movi    v0.2d, #0
        mov     x9, #0
5:      str     q0, [x25, x9]
        add     x9, x9, #16
        cmp     x9, x10
        b.lo    5b
        ldr     x0, [x19, #CTX_V_CACHE]
        bl      kv_head
        mov     x28, #0
6:      mov     x10, x14                        // v at this position, for each head
        mov     x11, x25
        add     x12, x27, x28, lsl #2
7:      ldr     s0, [x12]
        mov     x0, x11
        mov     x1, x26
        lsr     x2, x24, #2
        bl      saxpy_f32
        add     x11, x11, x24
        add     x12, x12, x13, lsl #2
        subs    x10, x10, #1
        b.ne    7b
        add     x26, x26, x24
        add     x28, x28, #1
        cmp     x28, x21
        b.ls    6b
        add     x22, x22, #1
        b       1b
9:      ldr     d8, [sp, #96]
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #112
        ret

// kv_head: x26 = position 0 of kv head x22 in the cache x0.
kv_head:
        ldr     x10, [x19, #CTX_MAX_SEQ]
        mul     x10, x10, x24
        madd    x9, x22, x10, x20
        add     x26, x0, x9
        ret

// group: for kv head x22's query heads: x14 = how many, x25 = the first
// one's part of the buffer x0, x27 = its row of scores; x13 = max_seq.
group:  ldp     x9, x10, [x19, #CTX_N_HEADS]
        udiv    x14, x9, x10
        mul     x9, x22, x14
        ldr     x13, [x19, #CTX_MAX_SEQ]
        madd    x25, x9, x24, x0
        mul     x9, x9, x13
        ldr     x27, [x19, #CTX_ATT_SCR]
        add     x27, x27, x9, lsl #2
        ret

        .section .rodata
        .balign 4
k_magic:        .word   ASMBIN_MAGIC

        .bss
        .balign 64
        .global g_ctx
g_ctx:  .space  CTX_SIZE
