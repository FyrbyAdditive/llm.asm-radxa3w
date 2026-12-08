// engine/constants.inc -- .asmbin v2 layout and the engine's context struct.
// File layout from alesha-pro/llm.asm shared/constants.inc (MIT); the context
// struct is ours.

// --- .asmbin header (128 bytes) ---
        .equ    ASMBIN_MAGIC, 0x4c4d5341        // "ASML"
        .equ    ASMBIN_VERSION, 2
        .equ    ASMBIN_FLAGS, 7                 // tied embeddings, QK norm, fp16 scales
        .equ    ASMBIN_HEADER, 128
        .equ    HDR_MAGIC, 0
        .equ    HDR_VERSION, 4
        .equ    HDR_DIM, 8                      // eight u32: dim, hidden_dim, n_layers,
        .equ    HDR_MAX_SEQ, 36                 // n_heads, n_kv_heads, head_dim, vocab, max_seq
        .equ    HDR_RMS_EPS, 40                 // f32
        .equ    HDR_ROPE_THETA, 44              // f32
        .equ    HDR_EOS_1, 48
        .equ    HDR_EOS_2, 52
        .equ    HDR_HT_MASK, 56
        .equ    HDR_FLAGS, 60
        .equ    HDR_OFF_TOKENIZER, 64           // u64 from here on
        .equ    HDR_OFF_EMBED, 72
        .equ    HDR_OFF_LAYERS, 80
        .equ    HDR_LAYER_STRIDE, 88
        .equ    HDR_OFF_FINAL_NORM, 96
        .equ    HDR_FILE_SIZE, 104
        .equ    HDR_OFF_LM_HEAD, 112            // 0: the embedding is the output head

// --- tokenizer section: four u64 offsets from the section start ---
        .equ    TOKH_B2T, 0                     // u32 token of each byte value
        .equ    TOKH_OFFSETS, 8                 // u32 start of each token's bytes, vocab + 1
        .equ    TOKH_BYTES, 16
        .equ    TOKH_HT, 24                     // merge table

// merge table: 2^19 entries of { u64 key, u32 merged, u32 rank }, open
// addressing, slot = (key * HT_MULT) >> HT_SHIFT, an empty entry has HT_EMPTY
        .equ    HT_KEY, 0
        .equ    HT_MERGED, 8
        .equ    HT_RANK, 12
        .equ    HT_EMPTY, 0xffffffff
        .equ    HT_SHIFT, 45
        .equ    HT_MASK, 0x7ffff
        .equ    HT_MULT, 0x9e3779b97f4a7c15

// --- Qwen3 chat template tokens ---
        .equ    TOK_IM_START, 151644
        .equ    TOK_IM_END, 151645
        .equ    TOK_THINK_START, 151667
        .equ    TOK_THINK_END, 151668
        .equ    TOK_USER, 872
        .equ    TOK_ASSISTANT, 77091
        .equ    TOK_NL, 198
        .equ    TOK_NL2, 271

        .equ    MAX_TOKENS, 8192                // prompt and reply buffers
        .ifndef BATCH
        .equ    BATCH, 16                       // prompt tokens taken through the layers together, at most
        .endif

// --- g_ctx: everything is a u64 unless noted ---
        .equ    CTX_DIM, 0                      // the eight header shape fields, in order
        .equ    CTX_HIDDEN, 8
        .equ    CTX_N_LAYERS, 16
        .equ    CTX_N_HEADS, 24
        .equ    CTX_N_KV_HEADS, 32
        .equ    CTX_HEAD_DIM, 40
        .equ    CTX_VOCAB, 48
        .equ    CTX_MAX_SEQ, 56
        .equ    CTX_Q_DIM, 64                   // n_heads * head_dim
        .equ    CTX_KV_DIM, 72                  // n_kv_heads * head_dim
        .equ    CTX_EOS_1, 80
        .equ    CTX_EOS_2, 88
        .equ    CTX_RMS_EPS, 96                 // f32
        .equ    CTX_ROPE_THETA, 100             // f32
        .equ    CTX_LAYER_STRIDE, 104
        // pointers into the model
        .equ    CTX_B2T, 112
        .equ    CTX_TOK_OFFS, 120
        .equ    CTX_TOK_BYTES, 128
        .equ    CTX_HT, 136
        .equ    CTX_EMB, 144
        .equ    CTX_LAYERS, 152
        .equ    CTX_FINAL_NORM, 160
        // buffers from the arena, in allocation order
        // The nine buffers of one token, CTX_X to CTX_UP. There are BATCH sets,
        // CTX_ROW bytes apart; these slots point into the set in hand.
        .equ    CTX_X, 168                      // residual stream [dim]
        .equ    CTX_XB, 176                     // normed input / projection output [dim]
        .equ    CTX_Q, 184                      // q [q_dim], then k and v [kv_dim] each,
        .equ    CTX_K, 192                      //   contiguous: one matmul fills all three
        .equ    CTX_V, 200
        .equ    CTX_ATT_OUT, 208                // [q_dim]
        .equ    CTX_ATT_SCR, 216                // scores [n_heads][max_seq]
        .equ    CTX_GATE, 224                   // gate, then up [hidden] each, contiguous
        .equ    CTX_UP, 232
        .equ    CTX_LOGITS, 240                 // [vocab]
        .equ    CTX_PROBS, 248                  // [vocab]
        .equ    CTX_INV_FREQ, 256               // f64 [head_dim / 2]
        .equ    CTX_COS, 264                    // [head_dim / 2]
        .equ    CTX_SIN, 272
        .equ    CTX_PROMPT, 280                 // u32 [MAX_TOKENS]
        .equ    CTX_GEN, 288                    // u32 [MAX_TOKENS]
        .equ    CTX_K_CACHE, 296                // [n_layers][n_kv_heads][max_seq][head_dim]
        .equ    CTX_V_CACHE, 304
        .equ    CTX_ROW, 312                    // bytes from one token's buffers (x to up) to the next's
        .equ    CTX_SIZE, 320
