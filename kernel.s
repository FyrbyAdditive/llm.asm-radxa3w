// ============================================================================
// kernel.s -- the program: boot banner, bootargs, chat loop.
//
//   void kernel_main(const void *dtb)      from boot.s; does not return
//
// Bootargs (key=value, space separated; a value may be "quoted", with \" and
// \\ inside): prompt max_tokens ctx threads think raw single_turn temp topp
// seed print_tokens shutdown llm_port llm_baud. Unknown keys are ignored.
// raw and single_turn apply to both ports.
//
// Console commands: /clear /new /reset  /think /nothink  /bench  /help
// /reboot  /halt. Any other line is a chat turn.
//
// One generation loop, generate, serves the console and the LLM port
// (serial.s).
//
//   s64 generate(text, len, max_tokens, flags, rng, out, poll, record,
//                temp, topp)                contract at the routine
//
// A chat turn, as upstream: the prompt's tokens are appended to the KV cache
// at g_pos (the conversation so far stays in the cache), the reply is decoded
// token by token and written as it comes, and the turn is closed in the cache
// with <|im_end|>\n so the next one lines up. When the next prompt would not
// leave 64 positions free, the conversation is reset first.
//
// Origin: after alesha-pro/llm.asm 02-baremetal-os/kernel.asm (MIT): the same
// options, commands, turn handling and statistics; written fresh.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"
        .include "engine/constants.inc"

// g_opt: one u64 per option unless noted
        .equ    O_MAX, 0
        .equ    O_CTX, 8
        .equ    O_THREADS, 16
        .equ    O_THINK, 24
        .equ    O_RAW, 32
        .equ    O_SINGLE, 40
        .equ    O_PRINT, 48
        .equ    O_SHUTDOWN, 56
        .equ    O_SEED, 64
        .equ    O_TEMP, 72                      // f32
        .equ    O_TOPP, 80                      // f32
        .equ    O_PROMPT, 88                    // length of g_prompt, 0: none
        .equ    O_POS, 96                       // tokens in the KV cache
        .equ    O_CORES, 104
        .equ    O_OWNER, 112                    // 4 if the last turn was the LLM port's
        .equ    O_LLM, 120                      // llm_port's first letter: f, t or o
        .equ    O_BAUD, 128
        .equ    O_POLL, 136                     // serial_busy when the port carries frames
        .equ    O_SIZE, 144
        .equ    TEXT_MAX, 1024

// generate's record, and its frame
        .equ    R_WHY, 0                        // u8: 0 end of turn, 1 limit, 2 stopped, 3 context full
        .equ    R_PROMPT, 2                     // u16: prompt tokens prefilled
        .equ    R_GEN, 4                        // u16: tokens generated
        .equ    R_POS, 6                        // u16: tokens in the KV cache afterwards
        .equ    R_PREFILL, 8                    // u64: ns
        .equ    R_DECODE, 16                    // u64: ns
        .equ    F_FLAGS, 96
        .equ    F_RNG, 104
        .equ    F_OUT, 112
        .equ    F_POLL, 120
        .equ    F_RECORD, 128
        .equ    F_TEMP, 136
        .equ    F_TOPP, 140

// key "name", kind, offset: one bootargs key. kind 0 number, 1 float, 2 the
// prompt's text, 3 a word, kept as its first letter.
.macro  key name, kind, offset
        .asciz  "\name"
        .byte   \kind, \offset
.endm

// tok reg, id: a token id too wide for one mov.
.macro  tok reg, id
        mov     \reg, #(\id) & 0xffff
        movk    \reg, #(\id) >> 16, lsl #16
.endm

        .text

fn kernel_main
        bl      fdt_scan
        mov     x0, #0                          // nothing at or below the image is free
        adrl    x1, __bss_end
        bl      mem_exclude
        adrl    x9, g_initrd
        ldp     x0, x1, [x9]
        sub     x1, x1, x0
        bl      mem_exclude
        mov     x0, #MAP_DEV_LO << 30           // nor is RAM mapped as devices
        mov     x1, #(MAP_DEV_HI - MAP_DEV_LO) << 30
        bl      mem_exclude
        .ifdef  BOARD_RADXA3W
        mov     x0, #NPU_MEM                    // nor is the NPU's memory (npu.s, which
        mov     x1, #NPU_MEM_SIZE               // takes this for the list's last entry)
        bl      mem_exclude
        .endif
        bl      arena_init

        adrl    x25, g_opt                      // x25 stays the options, for good
        mov     x9, #128
        mov     x10, #2048
        stp     x9, x10, [x25, #O_MAX]
        mov     x9, #42
        str     x9, [x25, #O_SEED]
        ldr     w9, k_topp
        str     w9, [x25, #O_TOPP]
        mov     x9, #'f'
        mov     x10, #0xc200                    // 115200
        movk    x10, #1, lsl #16
        stp     x9, x10, [x25, #O_LLM]
        bl      options

        ldr     x0, [x25, #O_THREADS]
        bl      smp_init
        str     x0, [x25, #O_CORES]
        adrl    x9, g_initrd
        ldp     x0, x1, [x9]
        subs    x1, x1, x0
        adr     x9, s_no_model
        b.eq    1f
        ldr     x2, [x25, #O_CTX]
        bl      model_init
        adr     x9, s_bad_model
        cbz     x0, 2f
1:      mov     x0, x9
        bl      fatal
2:
        .ifdef  BOARD_RADXA3W
        bl      npu_init                        // the NPU and its copy of the weights
        .endif
        bl      banner

        ldp     x9, x0, [x25, #O_LLM]           // the LLM port: frames, text or off
        cmp     x9, #'o'
        b.eq    4f
        cmp     x9, #'t'
        cset    x1, eq
        bl      llm_init
        ldr     x9, [x25, #O_LLM]
        cmp     x9, #'t'
        b.eq    4f
        adr     x9, serial_busy
        str     x9, [x25, #O_POLL]
        ldr     x0, [x25, #O_CORES]
        adrl    x9, g_ctx
        ldr     x1, [x9, #CTX_MAX_SEQ]
        bl      serial_init

4:      ldr     x1, [x25, #O_PROMPT]            // a prompt from bootargs runs first
        cbz     x1, repl
        adrl    x0, g_prompt
        bl      turn
        ldr     x9, [x25, #O_SHUTDOWN]
        cbnz    x9, halt

repl:   adr     x0, s_prompt
        bl      con_puts
1:      ldr     x9, [x25, #O_POLL]              // wait for a line, serving the
        cbz     x9, 2f                          // LLM port meanwhile
        bl      serial_idle
2:      bl      con_line
        tbnz    x0, #63, 1b
        cbz     x0, repl
        mov     x1, x0
        adrl    x0, g_line
        ldrb    w9, [x0]
        cmp     w9, #'/'
        b.eq    21f
        bl      turn
        b       repl
21:     adr     x1, t_cmd                       // a command: find it
3:      ldrb    w9, [x1]
        cbz     w9, help
        mov     x2, x0
4:      ldrb    w9, [x1], #1
        ldrb    w10, [x2], #1
        cmp     w9, w10
        b.ne    5f
        cbnz    w9, 4b
        ldrb    w9, [x1]                        // found: its handler
        adr     x10, t_jump
        add     x10, x10, x9, lsl #2
        br      x10
5:      cbz     w9, 6f                          // to the next name
        ldrb    w9, [x1], #1
        b       5b
6:      add     x1, x1, #1
        b       3b

t_jump: b       clear
        b       think
        b       nothink
        b       bench
        b       help
        b       reboot
        b       halt

clear:  str     xzr, [x25, #O_POS]
        adr     x0, s_cleared
        b       say
think:  mov     x9, #1
        str     x9, [x25, #O_THINK]
        adr     x0, s_think
        b       say
nothink:
        str     xzr, [x25, #O_THINK]
        adr     x0, s_nothink
        b       say
bench:  str     xzr, [x25, #O_POS]
        adr     x0, s_bench
        mov     x1, #s_bench_end - s_bench
        bl      turn
        .ifdef  BOARD_RADXA3W
        .ifdef  NPU_CHECK
        bl      npu_stats                       // the board's verification build: its counts
        .endif
        .endif
        b       repl
help:   adr     x0, s_help
say:    bl      con_puts
        b       repl
reboot: bl      smp_stop
        bl      sys_reset
halt:   bl      smp_stop
        bl      sys_off

// ----------------------------------------------------------------------------
// options: read g_bootargs into g_opt and g_prompt.
// x19 cursor, x20 the key's entry in t_keys.
// ----------------------------------------------------------------------------
options:
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x9, g_bootargs
        ldr     x19, [x9]
        cbz     x19, 9f
1:      ldrb    w9, [x19]                       // next word
        cbz     w9, 9f
        cmp     w9, #' '
        cinc    x19, x19, eq
        b.eq    1b
        adr     x20, t_keys
2:      ldrb    w9, [x20]                       // is it this key, then '='?
        cbz     w9, 5f
        mov     x1, x19
3:      ldrb    w9, [x20], #1
        cbz     w9, 4f
        ldrb    w10, [x1], #1
        cmp     w9, w10
        b.eq    3b
31:     ldrb    w9, [x20], #1                   // no: to the next key
        cbnz    w9, 31b
        add     x20, x20, #2
        b       2b
4:      ldrb    w10, [x1], #1
        cmp     w10, #'='
        b.eq    6f
        add     x20, x20, #2
        b       2b
5:      mov     x1, x19                         // not a key of ours: step over it
        adr     x20, t_none
6:      mov     x19, x1                         // x19 at the value
        ldrb    w9, [x20]
        adrl    x0, g_line                      // values are unpacked here,
        adrl    x10, g_prompt                   // the prompt in its own buffer
        cmp     w9, #2
        csel    x0, x10, x0, eq
        mov     x11, x0
        bl      value
        ldrb    w9, [x20]
        ldrb    w10, [x20, #1]
        cmp     w9, #3
        b.hi    1b                              // not ours
        b.lo    61f
        ldrb    w1, [x11]                       // a word: keep its first letter
61:     cmp     w9, #2
        b.lo    7f
        str     x1, [x25, x10]                  // text: keep its length
        b       1b
7:      mov     x0, x11
        cbnz    w9, 8f
        bl      parse_u64
        ldrb    w10, [x20, #1]
        str     x0, [x25, x10]
        b       1b
8:      bl      parse_f32
        ldrb    w10, [x20, #1]
        str     s0, [x25, x10]
        b       1b
9:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// value: copy the value at x19 to x0, NUL-terminated; x1 = its length. Bare,
// it ends at a space; in quotes, at the closing quote, and a backslash takes
// the next byte as it is. Leaves x19 after it. Uses x9, x12-x14.
value:  mov     x1, #0
        mov     w13, #' '
        ldrb    w9, [x19]
        cmp     w9, #'"'
        b.ne    1f
        mov     w13, #'"'
        add     x19, x19, #1
1:      ldrb    w9, [x19]
        cbz     w9, 4f
        add     x19, x19, #1
        cmp     w9, w13
        b.eq    4f
        mov     w14, #'\\'
        cmp     w13, #'"'
        ccmp    w9, w14, #0, eq
        b.ne    2f
        ldrb    w9, [x19]
        cbz     w9, 4f
        add     x19, x19, #1
2:      cmp     x1, #TEXT_MAX - 1
        b.hs    1b
        strb    w9, [x0, x1]
        add     x1, x1, #1
        b       1b
4:      strb    wzr, [x0, x1]
        ret

// ----------------------------------------------------------------------------
// turn: one chat turn from the console on the text x0, length x1: the reply
// as it comes, then the statistics.
// ----------------------------------------------------------------------------
turn:   stp     x29, x30, [sp, #-48]!
        str     x19, [sp, #16]
        mov     x2, #0
        ldr     x3, [x25, #O_THINK]
        cmp     x3, #0
        cset    x3, ne
        lsl     x3, x3, #1
        add     x4, x25, #O_SEED
        adr     x5, con_write
        ldr     x6, [x25, #O_POLL]
        ldr     s0, [x25, #O_TEMP]
        ldr     s1, [x25, #O_TOPP]
        add     x7, sp, #24
        bl      generate
        mov     w0, #'\n'
        bl      con_putc
        adrl    x19, g_ctx
        adr     x0, s_gtok
        ldr     x1, [x19, #CTX_GEN]
        ldrh    w2, [sp, #24 + R_GEN]
        bl      tokens

        adr     x0, s_prefill
        ldrh    w1, [sp, #24 + R_PROMPT]
        ldr     x2, [sp, #24 + R_PREFILL]
        mov     x3, x1
        bl      rate
        adr     x0, s_tps
        bl      con_puts
        adr     x0, s_decode
        ldrh    w1, [sp, #24 + R_GEN]
        ldr     x2, [sp, #24 + R_DECODE]
        subs    x3, x1, #1                      // forward passes timed: one fewer
        csinc   x3, x3, xzr, hi
        cmp     x1, #0
        csel    x3, x3, xzr, ne
        bl      rate
        adr     x0, s_cores
        bl      con_puts
        ldr     x0, [x25, #O_CORES]
        bl      put_u64
        adr     x0, s_ctx
        bl      con_puts
        ldrh    w0, [sp, #24 + R_POS]
        bl      put_u64
        mov     w0, #'/'
        bl      con_putc
        ldr     x0, [x19, #CTX_MAX_SEQ]
        bl      put_u64
        mov     w0, #'\n'
        bl      con_putc
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// ----------------------------------------------------------------------------
// s64 generate(const u8 *text, u64 len, u64 max_tokens, u64 flags, u64 *rng,
//              void (*out)(const u8 *, u64), u64 (*poll)(void), void *record,
//              float temp, float topp)
//
// One turn of the conversation, for either port. max_tokens 0 is the boot
// default. flags: bit 0 start a new conversation first, bit 1 think mode,
// bit 2 the request is the LLM port's. Each token's bytes go to out as they
// are decoded. poll, unless 0, is called before every forward pass and stops
// the turn by returning non-zero. The record (R_*) is filled in, and its
// first byte returned: why the turn ended.
//
// The engine has one KV cache: a turn from the other port than the last one
// starts a new conversation. When the prompt does not leave 64 positions
// free, the console's conversation starts over, and the LLM port's request
// is refused instead: nothing is done and -1 returned.
//
// x19 ctx, x20 prompt tokens, x21 position, x22 counter, x23 token,
// x24 token limit, x26 why it ended, x27, x28 prefill and decode time in ns.
// ----------------------------------------------------------------------------
fn generate
        stp     x29, x30, [sp, #-144]!
        mov     x29, sp
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x27, x28, [sp, #64]
        str     x26, [sp, #80]
        stp     x3, x4, [sp, #F_FLAGS]
        stp     x5, x6, [sp, #F_OUT]
        str     x7, [sp, #F_RECORD]
        stp     s0, s1, [sp, #F_TEMP]
        ldr     x24, [x25, #O_MAX]
        cmp     x2, #0
        csel    x24, x24, x2, eq
        mov     x20, x0
        mov     x21, x1
        adrl    x19, g_ctx

        and     x9, x3, #4                      // whose turn was the last one?
        ldr     x10, [x25, #O_OWNER]
        str     x9, [x25, #O_OWNER]
        ldr     x11, [x25, #O_POS]
        cmp     x9, x10
        ccmp    x11, #0, #4, ne
        b.eq    1f
        adr     x0, s_owner                     // the other port's: it is gone
        bl      con_puts
        b       2f
1:      ldr     x9, [sp, #F_FLAGS]
        tbz     x9, #0, 3f
2:      str     xzr, [x25, #O_POS]

3:      mov     x0, x20
        mov     x1, x21
        ldr     x2, [x19, #CTX_PROMPT]
        mov     x3, #MAX_TOKENS
        ldr     x9, [x25, #O_RAW]
        cbz     x9, 4f
        bl      tok_encode
        b       5f
4:      ldr     x4, [sp, #F_FLAGS]
        ubfx    x4, x4, #1, #1
        bl      tok_chat
5:      mov     x20, x0
        ldr     x21, [x25, #O_POS]
        ldr     x10, [x19, #CTX_MAX_SEQ]
        ldr     x11, [sp, #F_FLAGS]
        ldr     x9, [x25, #O_SINGLE]
        cbnz    x9, 6f
        cbz     x21, 7f
        add     x9, x21, x20
        add     x9, x9, #64
        cmp     x9, x10
        b.lo    7f
        mov     x0, #-1                         // no room
        tbnz    x11, #2, 19f
        adr     x0, s_full
        bl      con_puts
6:      mov     x21, #0
7:      ldr     x10, [x19, #CTX_MAX_SEQ]
        cmp     x20, x10
        csel    x20, x20, x10, ls
        ldr     x11, [sp, #F_FLAGS]
        tbnz    x11, #2, 8f
        adr     x0, s_ptok
        ldr     x1, [x19, #CTX_PROMPT]
        mov     x2, x20
        bl      tokens

8:      bl      timer_ns                        // prefill
        mov     x27, x0
        mov     x22, #0
        mov     x26, #2
        cbz     x20, 10f
9:      bl      poll                            // a batch of tokens at a time
        cbnz    x0, 10f
        ldr     x9, [x19, #CTX_PROMPT]
        add     x0, x9, x22, lsl #2
        sub     x1, x20, x22
        mov     x2, x21
        ldr     s0, [x29, #F_TEMP]              // logits for the last one: all of
        fcmp    s0, #0.0                        // them (1), or for a greedy pick
        mov     x3, #1                          // enough to find the largest (2)
        cinc    x3, x3, le
        bl      forward_n
        add     x22, x22, x0
        add     x21, x21, x0
        cmp     x22, x20
        b.lo    9b
        mov     x26, #0
10:     bl      timer_ns
        sub     x27, x0, x27
        mov     x28, x0
        cbz     x26, 11f
        mov     x20, x22                        // stopped in the prompt: the turn
        mov     x22, #0                         // is as if never begun
        mov     x28, #0
        ldr     x21, [x25, #O_POS]
        b       18f

11:     mov     x22, #0                         // decode
12:     bl      pick
        mov     x23, x0
        ldp     x9, x10, [x19, #CTX_EOS_1]
        cmp     x22, x24
        ccmp    x23, x9, #4, lo
        ccmp    x23, x10, #4, ne
        b.eq    13f                             // enough, or end of turn
        ldr     x9, [x19, #CTX_GEN]
        str     w23, [x9, x22, lsl #2]
        add     x22, x22, #1
        mov     x0, x23
        bl      tok_bytes
        ldr     x9, [sp, #F_OUT]
        blr     x9
        mov     x26, #3
        ldr     x9, [x19, #CTX_MAX_SEQ]
        cmp     x21, x9
        b.hs    13f                             // context full
        mov     x26, #1
        cmp     x22, x24
        b.hs    13f                             // at the limit: cut here
        mov     x26, #2
        bl      poll
        cbnz    x0, 13f                         // stopped: cut here
        mov     x26, #0
        mov     x0, x23
        mov     x1, x21
        ldr     s0, [x29, #F_TEMP]
        fcmp    s0, #0.0
        mov     x2, #1
        cinc    x2, x2, le
        bl      forward
        add     x21, x21, #1
        b       12b
13:     bl      timer_ns
        sub     x28, x0, x28

        ldr     x9, [x25, #O_SINGLE]            // close the turn in the cache
        cbz     x9, 14f
        mov     x21, #0
        b       17f
14:     sub     x9, x26, #1                     // a cut reply: its last token first
        cmp     x9, #1
        b.hi    15f
        mov     x0, x23
        mov     x1, x21
        mov     x2, #0
        bl      forward
        add     x21, x21, #1
15:     ldr     x9, [x25, #O_RAW]
        ldr     x10, [x19, #CTX_MAX_SEQ]
        add     x11, x21, #2
        cmp     x11, x10
        ccmp    x9, #0, #0, ls
        b.ne    17f
        tok     w0, TOK_IM_END
        mov     x1, x21
        mov     x2, #0
        bl      forward
        mov     w0, #TOK_NL
        add     x1, x21, #1
        mov     x2, #0
        bl      forward
        add     x21, x21, #2
17:     str     x21, [x25, #O_POS]
18:     ldr     x9, [sp, #F_RECORD]
        strh    w26, [x9, #R_WHY]
        strh    w20, [x9, #R_PROMPT]
        strh    w22, [x9, #R_GEN]
        strh    w21, [x9, #R_POS]
        stp     x27, x28, [x9, #R_PREFILL]
        mov     x0, x26
19:     ldr     x26, [sp, #80]
        ldp     x27, x28, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #144
        ret

// poll: x0 = non-zero if the turn's poll routine says to stop.
poll:   ldr     x9, [x29, #F_POLL]
        mov     x0, #0
        cbz     x9, 1f
        br      x9
1:      ret

// pick: x0 = the next token, greedy unless temp > 0.
pick:   ldr     x0, [x19, #CTX_LOGITS]
        ldr     s0, [x29, #F_TEMP]
        fcmp    s0, #0.0
        b.gt    1f
        ldr     x1, [x19, #CTX_VOCAB]
        b       argmax
1:      ldr     x1, [x19, #CTX_PROBS]
        ldr     x2, [x19, #CTX_VOCAB]
        ldr     s1, [x29, #F_TOPP]
        ldr     x3, [x29, #F_RNG]
        b       sample_top_p

// tokens: with print_tokens=1, the label x0, then x2 token ids from x1.
tokens: ldr     x9, [x25, #O_PRINT]
        cbz     x9, 3f
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x1
        add     x20, x1, x2, lsl #2
        bl      con_puts
1:      cmp     x19, x20
        b.hs    2f
        ldr     w0, [x19], #4
        bl      put_u64
        cmp     x19, x20
        b.hs    2f
        mov     w0, #','
        bl      con_putc
        b       1b
2:      mov     w0, #'\n'
        bl      con_putc
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
3:      ret

// rate: "<label x0><x1> tok in <ms> ms (<x3 per second>", from x2 ns.
rate:   stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x1
        cmp     x2, #0
        csinc   x20, x2, xzr, ne
        mov     x21, x3
        bl      con_puts
        mov     x0, x19
        bl      put_u64
        adr     x0, s_tok_in
        bl      con_puts
        ucvtf   d0, x20
        ldr     d1, k_1e6
        fdiv    d0, d0, d1
        bl      put_f2
        adr     x0, s_ms
        bl      con_puts
        ucvtf   d0, x21
        ldr     d1, k_1e9
        fmul    d0, d0, d1
        ucvtf   d1, x20
        fdiv    d0, d0, d1
        bl      put_f2
        ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// banner: what booted.
banner: stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x19, g_ctx
        adr     x0, s_ban1
        bl      con_puts
        ldr     x0, [x25, #O_CORES]
        bl      put_u64
        adr     x0, s_ban2
        bl      con_puts
        adrl    x9, g_cpus
        ldr     x0, [x9]
        bl      put_u64
        adr     x0, s_ban3
        bl      con_puts
        adrl    x9, g_arena
        ldr     x0, [x9, #16]
        lsr     x0, x0, #20
        bl      put_u64
        adr     x0, s_ban4
        bl      con_puts
        adrl    x9, g_initrd
        ldp     x10, x0, [x9]
        sub     x0, x0, x10
        lsr     x0, x0, #20
        bl      put_u64
        adr     x0, s_ban5
        bl      con_puts
        ldr     x0, [x19, #CTX_N_LAYERS]
        bl      put_u64
        adr     x0, s_ban6
        bl      con_puts
        ldr     x0, [x19, #CTX_MAX_SEQ]
        bl      put_u64
        adr     x0, s_ban7
        bl      con_puts
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

        .section .rodata
        .balign 8
k_1e6:          .quad   0x412e848000000000
k_1e9:          .quad   0x41cdcd6500000000
k_topp:         .word   0x3f733333              // 0.95

t_keys:         key     prompt, 2, O_PROMPT
                key     max_tokens, 0, O_MAX
                key     ctx, 0, O_CTX
                key     threads, 0, O_THREADS
                key     think, 0, O_THINK
                key     raw, 0, O_RAW
                key     single_turn, 0, O_SINGLE
                key     temp, 1, O_TEMP
                key     topp, 1, O_TOPP
                key     seed, 0, O_SEED
                key     print_tokens, 0, O_PRINT
                key     shutdown, 0, O_SHUTDOWN
                key     llm_port, 3, O_LLM
                key     llm_baud, 0, O_BAUD
                .byte   0
t_none:         .byte   4, 0                    // an unknown key: unpack and drop

// command names, each followed by its index in t_jump
t_cmd:          .asciz  "/clear"
                .byte   0
                .asciz  "/new"
                .byte   0
                .asciz  "/reset"
                .byte   0
                .asciz  "/think"
                .byte   1
                .asciz  "/nothink"
                .byte   2
                .asciz  "/bench"
                .byte   3
                .asciz  "/help"
                .byte   4
                .asciz  "/reboot"
                .byte   5
                .asciz  "/halt"
                .byte   6
                .byte   0

s_ban1:         .asciz  "\n==============================================================\n  llm.asm-radxa3w | Qwen3 on bare metal, pure A64 assembly\n  cores : "
s_ban2:         .asciz  " online of "
s_ban3:         .asciz  "\n  arena : "
s_ban4:         .asciz  " MiB\n  model : "
s_ban5:         .asciz  " MiB, "
s_ban6:         .asciz  " layers, ctx="
s_ban7:         .asciz  "\n==============================================================\n"
s_prompt:       .asciz  "\nasm-llm> "
s_help:         .asciz  "commands: /clear /think /nothink /bench /reboot /halt /help\n"
s_cleared:      .asciz  "[chat] history cleared\n"
s_think:        .asciz  "[mode] think=1\n"
s_nothink:      .asciz  "[mode] think=0\n"
s_full:         .asciz  "[chat] context full, starting over\n"
s_owner:        .asciz  "[chat] the other port took the model, history cleared\n"
s_ptok:         .asciz  "PROMPT_TOKENS:"
s_gtok:         .asciz  "GEN_TOKENS:"
s_prefill:      .asciz  "[prefill] "
s_decode:       .asciz  "[decode]  "
s_tok_in:       .asciz  " tok in "
s_ms:           .asciz  " ms ("
s_tps:          .asciz  " tok/s)\n"
s_cores:        .asciz  " tok/s, cores="
s_ctx:          .asciz  ") ctx="
s_no_model:     .asciz  "\nfatal: no model (pass it as the initrd)\n"
s_bad_model:    .asciz  "\nfatal: not a complete .asmbin v2 Qwen3 Q8_0 model\n"
s_bench:        .ascii  "Explain how a CPU cache works in 3 concise sentences."
s_bench_end:

        .bss
        .balign 8
g_opt:          .space  O_SIZE
g_prompt:       .space  TEXT_MAX
