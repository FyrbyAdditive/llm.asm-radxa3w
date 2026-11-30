// ============================================================================
// kernel.s -- the program: boot banner, bootargs, chat loop.
//
//   void kernel_main(const void *dtb)      from boot.s; does not return
//
// Bootargs (key=value, space separated; a value may be "quoted", with \" and
// \\ inside): prompt max_tokens ctx threads think raw single_turn temp topp
// seed print_tokens shutdown. Unknown keys are ignored.
//
// Console commands: /clear /new /reset  /think /nothink  /bench  /help
// /reboot  /halt. Any other line is a chat turn.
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
        .equ    O_SIZE, 112
        .equ    TEXT_MAX, 1024

// key "name", kind, offset: one bootargs key. kind 0 number, 1 float, 2 text.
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
        bl      arena_init

        adrl    x25, g_opt                      // x25 stays the options, for good
        mov     x9, #128
        mov     x10, #2048
        stp     x9, x10, [x25, #O_MAX]
        mov     x9, #42
        str     x9, [x25, #O_SEED]
        ldr     w9, k_topp
        str     w9, [x25, #O_TOPP]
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
2:      bl      banner

        ldr     x1, [x25, #O_PROMPT]            // a prompt from bootargs runs first
        cbz     x1, repl
        adrl    x0, g_prompt
        bl      turn
        ldr     x9, [x25, #O_SHUTDOWN]
        cbnz    x9, halt

repl:   adr     x0, s_prompt
        bl      con_puts
1:      bl      con_line
        tbnz    x0, #63, 1b
        cbz     x0, repl
        mov     x1, x0
        adrl    x0, g_line
        ldrb    w9, [x0]
        cmp     w9, #'/'
        b.eq    2f
        bl      turn
        b       repl
2:      adr     x1, t_cmd                       // a command: find it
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
        cmp     w9, #2
        b.hi    1b                              // not ours
        b.ne    7f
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
// turn: one chat turn on the text x0, length x1.
// x19 ctx, x20 prompt tokens, x21 position, x22 counter, x23 token,
// x24 token limit, x26 set if the reply was cut at the limit,
// x27, x28 prefill and decode time in ns.
// ----------------------------------------------------------------------------
turn:   stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x27, x28, [sp, #64]
        str     x26, [sp, #80]
        adrl    x19, g_ctx
        ldr     x2, [x19, #CTX_PROMPT]
        mov     x3, #MAX_TOKENS
        ldr     x9, [x25, #O_RAW]
        cbz     x9, 1f
        bl      tok_encode
        b       2f
1:      ldr     x4, [x25, #O_THINK]
        bl      tok_chat
2:      mov     x20, x0
        cbz     x20, 19f
        ldr     x21, [x25, #O_POS]
        ldr     x10, [x19, #CTX_MAX_SEQ]
        ldr     x9, [x25, #O_SINGLE]
        cbnz    x9, 3f
        cbz     x21, 4f
        add     x9, x21, x20
        add     x9, x9, #64
        cmp     x9, x10
        b.lo    4f
        adr     x0, s_full                      // no room: start over
        bl      con_puts
3:      mov     x21, #0
4:      ldr     x10, [x19, #CTX_MAX_SEQ]
        cmp     x20, x10
        csel    x20, x20, x10, ls
        adr     x0, s_ptok
        ldr     x1, [x19, #CTX_PROMPT]
        mov     x2, x20
        bl      tokens

        bl      timer_ns                        // prefill
        mov     x27, x0
        mov     x22, #0
5:      ldr     x9, [x19, #CTX_PROMPT]
        ldr     w0, [x9, x22, lsl #2]
        mov     x1, x21
        add     x22, x22, #1
        cmp     x22, x20
        cset    x2, eq                          // logits for the last one only
        bl      forward
        add     x21, x21, #1
        cmp     x22, x20
        b.lo    5b
        bl      timer_ns
        sub     x27, x0, x27
        mov     x28, x0

        ldr     x24, [x25, #O_MAX]              // decode
        mov     x22, #0
        mov     x26, #0
6:      bl      pick
        mov     x23, x0
        ldp     x9, x10, [x19, #CTX_EOS_1]
        cmp     x22, x24
        ccmp    x23, x9, #4, lo
        ccmp    x23, x10, #4, ne
        b.eq    8f                              // enough, or end of turn
        ldr     x9, [x19, #CTX_GEN]
        str     w23, [x9, x22, lsl #2]
        add     x22, x22, #1
        mov     x0, x23
        bl      tok_bytes
        bl      con_write
        ldr     x9, [x19, #CTX_MAX_SEQ]
        cmp     x21, x9
        b.hs    8f                              // context full
        cmp     x22, x24
        cset    x26, hs
        b.hs    8f                              // at the limit: cut here
        mov     x0, x23
        mov     x1, x21
        mov     x2, #1
        bl      forward
        add     x21, x21, #1
        b       6b
8:      bl      timer_ns
        sub     x28, x0, x28
        mov     w0, #'\n'
        bl      con_putc

        ldr     x9, [x25, #O_SINGLE]            // close the turn in the cache
        cbz     x9, 9f
        mov     x21, #0
        b       10f
9:      cbz     x26, 91f                        // a cut reply: its last token first
        mov     x0, x23
        mov     x1, x21
        mov     x2, #0
        bl      forward
        add     x21, x21, #1
91:     ldr     x9, [x25, #O_RAW]
        ldr     x10, [x19, #CTX_MAX_SEQ]
        add     x11, x21, #2
        cmp     x11, x10
        ccmp    x9, #0, #0, lo
        b.ne    10f
        tok     w0, TOK_IM_END
        mov     x1, x21
        mov     x2, #0
        bl      forward
        mov     w0, #TOK_NL
        add     x1, x21, #1
        mov     x2, #0
        bl      forward
        add     x21, x21, #2
10:     str     x21, [x25, #O_POS]
        adr     x0, s_gtok
        ldr     x1, [x19, #CTX_GEN]
        mov     x2, x22
        bl      tokens

        adr     x0, s_prefill                   // statistics
        mov     x1, x20
        mov     x2, x27
        mov     x3, x20
        bl      rate
        adr     x0, s_tps
        bl      con_puts
        adr     x0, s_decode
        mov     x1, x22
        mov     x2, x28
        subs    x3, x22, #1                     // forward passes timed: one fewer
        csinc   x3, x3, xzr, hi
        cmp     x22, #0
        csel    x3, x3, xzr, ne
        bl      rate
        adr     x0, s_cores
        bl      con_puts
        ldr     x0, [x25, #O_CORES]
        bl      put_u64
        adr     x0, s_ctx
        bl      con_puts
        mov     x0, x21
        bl      put_u64
        mov     w0, #'/'
        bl      con_putc
        ldr     x0, [x19, #CTX_MAX_SEQ]
        bl      put_u64
        mov     w0, #'\n'
        bl      con_putc
19:     ldr     x26, [sp, #80]
        ldp     x27, x28, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

// pick: x0 = the next token, greedy unless temp > 0.
pick:   ldr     x0, [x19, #CTX_LOGITS]
        ldr     s0, [x25, #O_TEMP]
        fcmp    s0, #0.0
        b.gt    1f
        ldr     x1, [x19, #CTX_VOCAB]
        b       argmax
1:      ldr     x1, [x19, #CTX_PROBS]
        ldr     x2, [x19, #CTX_VOCAB]
        ldr     s1, [x25, #O_TOPP]
        add     x3, x25, #O_SEED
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
                .byte   0
t_none:         .byte   3, 0                    // an unknown key: unpack and drop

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

s_ban1:         .asciz  "\n==============================================================\n  llm.asm-pi | Qwen3 on bare metal, pure A64 assembly\n  cores : "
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
