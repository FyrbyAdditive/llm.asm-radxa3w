// ============================================================================
// engine/tokenizer.s -- byte-level BPE on the model's own tables.
//
// Exported (AAPCS64; leaf routines, no callee-saved register is touched
// except by tok_chat, which saves what it uses):
//   u64  tok_encode(const u8 *text, u64 len, u32 *out, u64 max) -> tokens
//   u64  tok_chat(const u8 *text, u64 len, u32 *out, u64 max, u64 think)
//                 the text wrapped as one user turn of the Qwen3 chat template,
//                 ready for the assistant to answer; max >= 16
//   (ptr, len) tok_bytes(u64 id)         a token's bytes in x0, x1; len 0 for
//                                        an id outside the vocabulary
//
// The merge table is the hash table the exporter built: key = left << 32 |
// right, value = merged token and rank. Encoding repeatedly applies the
// lowest-ranked merge present anywhere in the sequence, as upstream does.
//
// Origin: alesha-pro/llm.asm shared/tokenizer.asm and its A64 translation
// jpr5/llm.asm aarch64/tokenizer.s @251f38d, both MIT. Rewritten here without
// the pre-tokenizer, with lengths passed instead of C strings, and with
// tok_bytes returning the bytes instead of writing them. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .text

// ----------------------------------------------------------------------------
// u64 tok_encode(const u8 *text, u64 len, u32 *out, u64 max)
// Text longer than max bytes is cut at max.
// ----------------------------------------------------------------------------
fn tok_encode
        cmp     x1, x3
        csel    x12, x1, x3, ls                 // n
        cbz     x12, 9f
        adrl    x8, g_ctx
        ldr     x9, [x8, #CTX_B2T]
        ldr     x10, [x8, #CTX_HT]
        mov     x3, #0
1:      ldrb    w4, [x0, x3]                    // one token per byte
        ldr     w4, [x9, x4, lsl #2]
        str     w4, [x2, x3, lsl #2]
        add     x3, x3, #1
        cmp     x3, x12
        b.lo    1b
        ldr     x16, k_ht_mult
2:      cmp     x12, #2                         // find the lowest-ranked pair
        b.lo    9f
        mov     w13, #HT_EMPTY                  // best rank
        mov     x3, #0
        sub     x5, x12, #1
3:      add     x6, x2, x3, lsl #2
        ldp     w7, w8, [x6]
        orr     x7, x8, x7, lsl #32             // key
        mul     x4, x7, x16
        lsr     x4, x4, #HT_SHIFT
4:      add     x6, x10, x4, lsl #4             // probe
        ldr     w8, [x6, #HT_RANK]
        cmn     w8, #1
        b.eq    5f                              // empty: no such merge
        ldr     x1, [x6, #HT_KEY]
        add     x4, x4, #1
        and     x4, x4, #HT_MASK
        cmp     x1, x7
        b.ne    4b
        cmp     w8, w13
        b.hs    5f
        mov     w13, w8
        mov     x14, x3                         // where
        ldr     w15, [x6, #HT_MERGED]           // what
5:      add     x3, x3, #1
        cmp     x3, x5
        b.lo    3b
        cmn     w13, #1
        b.eq    9f                              // nothing left to merge
        add     x6, x2, x14, lsl #2
        str     w15, [x6], #4
        sub     x12, x12, #1
        sub     x5, x12, x14                    // close the gap: move
        sub     x5, x5, #1                      // n - 1 - where tokens
6:      subs    x5, x5, #1
        b.lo    2b
        ldr     w7, [x6, #4]
        str     w7, [x6], #4
        b       6b
9:      mov     x0, x12
        ret

// ----------------------------------------------------------------------------
// u64 tok_chat(const u8 *text, u64 len, u32 *out, u64 max, u64 think)
//   <|im_start|>user\n TEXT <|im_end|>\n<|im_start|>assistant\n
// followed, unless think is set, by an empty <think>\n\n</think>\n\n block.
// ----------------------------------------------------------------------------
fn tok_chat
        push2   x29, x30
        push2   x19, x20
        mov     x19, x2
        mov     x20, x4
        adr     x9, k_chat
        ldp     w10, w11, [x9]                  // the three tokens before the text
        stp     w10, w11, [x2]
        ldr     w10, [x9, #8]
        str     w10, [x2, #8]
        add     x2, x2, #12
        sub     x3, x3, #16
        bl      tok_encode
        add     x0, x0, #3
        add     x10, x19, x0, lsl #2
        adr     x9, k_chat + 12
        mov     w11, #5                         // the five after it
        cbnz    x20, 1f
        mov     w11, #9                         // and the empty think block
1:      add     x0, x0, x11
2:      ldr     w12, [x9], #4
        str     w12, [x10], #4
        subs    w11, w11, #1
        b.ne    2b
        pop2    x19, x20
        pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// (const u8 *ptr, u64 len) tok_bytes(u64 id)
// ----------------------------------------------------------------------------
fn tok_bytes
        adrl    x9, g_ctx
        ldr     x10, [x9, #CTX_VOCAB]
        mov     x1, #0
        cmp     x0, x10
        b.hs    1f
        ldr     x10, [x9, #CTX_TOK_OFFS]
        add     x10, x10, x0, lsl #2
        ldp     w11, w12, [x10]
        sub     x1, x12, x11
        ldr     x0, [x9, #CTX_TOK_BYTES]
        add     x0, x0, x11
1:      ret

        .section .rodata
        .balign 8
k_ht_mult:      .quad   HT_MULT
k_chat:         .word   TOK_IM_START, TOK_USER, TOK_NL
                .word   TOK_IM_END, TOK_NL, TOK_IM_START, TOK_ASSISTANT, TOK_NL
                .word   TOK_THINK_START, TOK_NL2, TOK_THINK_END, TOK_NL2
