// ============================================================================
// tests/run.s -- the engine as a Linux program (test-time only).
//
//   run MODEL THREADS MAX_TOKENS THINK PROMPT
//
// One greedy chat turn, as upstream's run_inference does it: the reply's
// bytes and a newline on stdout; on stderr the token ids, in the oracle's
// format, for tests/parity.py:
//   PROMPT_TOKENS:1,2,3
//   GEN_TOKENS:4,5,6
// Exit status 0, or 1 for a bad command line or model.
//
// This file supplies what the image gets from its platform: arena_alloc,
// cpu_off, and thread start. Buffers are filled with 0xff before use, so an
// engine that read memory it had not written would not get zeros by luck.
// The threads run smp.s's own worker loop.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "engine/constants.inc"

        .equ    SYS_OPENAT, 56
        .equ    SYS_WRITE, 64
        .equ    SYS_FSTAT, 80
        .equ    SYS_EXIT, 93
        .equ    SYS_EXIT_GROUP, 94
        .equ    SYS_CLONE, 220
        .equ    SYS_MMAP, 222
        .equ    CLONE_THREAD_FLAGS, 0x50f00     // VM FS FILES SIGHAND THREAD SYSVSEM
        .equ    STACK, 1 << 16
        .equ    CONTEXT, 2048                   // the oracle's default
        .equ    POOL_THREADS, 8                 // smp.s

        .text
        .global _start
_start: ldr     x9, [sp]
        cmp     x9, #6
        b.ne    fail
        add     x28, sp, #16                    // argv[1..]

        mov     x0, #-100                       // map the model
        ldr     x1, [x28]
        mov     x2, #0
        mov     x8, #SYS_OPENAT
        svc     #0
        tbnz    x0, #63, fail
        mov     x19, x0
        adrl    x1, scratch
        mov     x8, #SYS_FSTAT
        svc     #0
        adrl    x9, scratch
        ldr     x20, [x9, #48]                  // st_size
        mov     x0, #0
        mov     x1, x20
        mov     x2, #1                          // PROT_READ
        mov     x3, #2                          // MAP_PRIVATE
        mov     x4, x19
        mov     x5, #0
        mov     x8, #SYS_MMAP
        svc     #0
        tbnz    x0, #63, fail
        mov     x1, x20
        mov     x2, #CONTEXT
        bl      model_init
        cbnz    x0, fail

        ldr     x0, [x28, #8]                   // threads
        bl      number
        mov     x21, x0
        adrl    x9, g_pool
        str     x21, [x9, #POOL_THREADS]
        mov     x22, #1
1:      cmp     x22, x21
        b.hs    2f
        mov     x0, #STACK
        bl      map
        add     x1, x0, #STACK
        str     x22, [x1, #-16]!                // the thread's number, on its stack
        mov     x0, #CLONE_THREAD_FLAGS & 0xffff
        movk    x0, #CLONE_THREAD_FLAGS >> 16, lsl #16
        mov     x2, #0
        mov     x3, #0
        mov     x4, #0
        mov     x8, #SYS_CLONE
        svc     #0
        cbnz    x0, 11f
        ldr     x0, [sp]                        // in the new thread
        b       smp_worker
11:     add     x22, x22, #1
        b       1b

2:      ldr     x0, [x28, #16]                  // max tokens
        bl      number
        mov     x23, x0
        ldr     x0, [x28, #24]                  // think
        bl      number
        mov     x4, x0
        ldr     x0, [x28, #32]                  // prompt
        mov     x1, #0
3:      ldrb    w9, [x0, x1]
        add     x1, x1, #1
        cbnz    w9, 3b
        sub     x1, x1, #1
        adrl    x19, g_ctx
        ldr     x2, [x19, #CTX_PROMPT]
        mov     x3, #MAX_TOKENS
        bl      tok_chat
        mov     x24, x0                         // prompt tokens
        adr     x0, s_prompt
        ldr     x1, [x19, #CTX_PROMPT]
        mov     x2, x24
        bl      csv

        mov     x25, #0                         // pos
4:      ldr     x9, [x19, #CTX_PROMPT]          // prefill, a batch at a time
        add     x0, x9, x25, lsl #2
        sub     x1, x24, x25
        mov     x2, x25
        mov     x3, #2                          // logits for the last one, for a greedy pick
        bl      forward_n
        add     x25, x25, x0
        cmp     x25, x24
        b.lo    4b

        mov     x26, #0                         // tokens generated
5:      ldr     x0, [x19, #CTX_LOGITS]          // decode, greedy
        ldr     x1, [x19, #CTX_VOCAB]
        bl      argmax
        mov     x27, x0
        ldp     x9, x10, [x19, #CTX_EOS_1]
        cmp     x26, x23
        ccmp    x27, x9, #4, lo
        ccmp    x27, x10, #4, ne
        b.eq    6f                              // enough, or end of turn
        ldr     x9, [x19, #CTX_GEN]
        str     w27, [x9, x26, lsl #2]
        add     x26, x26, #1
        mov     x0, x27
        bl      tok_bytes
        mov     x2, x1
        mov     x1, x0
        mov     x0, #1
        bl      write
        ldr     x9, [x19, #CTX_MAX_SEQ]
        cmp     x26, x23
        ccmp    x25, x9, #2, lo
        b.hs    6f                              // enough, or the context is full
        mov     x0, x27
        mov     x1, x25
        mov     x2, #2
        bl      forward
        .ifdef  H2_STATS                        // rows the output layer's second pass took: total, steps
        adrl    x9, g_h2
        ldr     x9, [x9, #56]
        adrl    x10, h2stats
        ldp     w11, w12, [x10]
        add     w11, w11, w9
        add     w12, w12, #1
        stp     w11, w12, [x10]
        .endif
        add     x25, x25, #1
        b       5b
6:      mov     x0, #1
        adr     x1, s_nl
        mov     x2, #1
        bl      write
        .ifdef  H2_STATS
        adr     x0, s_h2
        adrl    x1, h2stats
        mov     x2, #2
        bl      csv
        .endif
        adr     x0, s_gen
        ldr     x1, [x19, #CTX_GEN]
        mov     x2, x26
        bl      csv
        bl      smp_stop
        mov     x0, #0
        b       exit
fail:   mov     x0, #1
exit:   mov     x8, #SYS_EXIT_GROUP
        svc     #0

// number: x0 = the decimal number in the string x0.
number: mov     x9, x0
        mov     x0, #0
        mov     x10, #10
1:      ldrb    w11, [x9], #1
        subs    w11, w11, #'0'
        b.lo    2f
        cmp     w11, #9
        b.hi    2f
        madd    x0, x0, x10, x11
        b       1b
2:      ret

// write: all x2 bytes at x1 to file x0.
write:  mov     x9, x0
1:      cbz     x2, 2f
        mov     x0, x9
        mov     x8, #SYS_WRITE
        svc     #0
        cmp     x0, #0
        b.le    fail
        add     x1, x1, x0
        sub     x2, x2, x0
        b       1b
2:      ret

// csv: to stderr, the string x0, then x2 token ids from x1, then a newline.
csv:    stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x1
        mov     x20, x2
        mov     x1, x0
        mov     x2, #0
1:      ldrb    w9, [x1, x2]
        add     x2, x2, #1
        cbnz    w9, 1b
        sub     x2, x2, #1
        mov     x0, #2
        bl      write
        mov     x21, #0
2:      cmp     x21, x20
        b.hs    5f
        ldr     w9, [x19, x21, lsl #2]
        adrl    x1, scratch + 32
        mov     x10, #10
        mov     x2, #0
        cbz     x21, 3f
        mov     w11, #','
3:      udiv    x12, x9, x10                    // digits, last first
        msub    x13, x12, x10, x9
        add     w13, w13, #'0'
        strb    w13, [x1, #-1]!
        add     x2, x2, #1
        mov     x9, x12
        cbnz    x9, 3b
        cbz     x21, 4f
        strb    w11, [x1, #-1]!
        add     x2, x2, #1
4:      mov     x0, #2
        bl      write
        add     x21, x21, #1
        b       2b
5:      mov     x0, #2
        adr     x1, s_nl
        mov     x2, #1
        bl      write
        ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// map: x0 = x0 bytes of fresh memory, page aligned.
map:    mov     x1, x0
        mov     x0, #0
        mov     x2, #3                          // PROT_READ | PROT_WRITE
        mov     x3, #0x22                       // MAP_PRIVATE | MAP_ANONYMOUS
        mov     x4, #-1
        mov     x5, #0
        mov     x8, #SYS_MMAP
        svc     #0
        tbnz    x0, #63, fail
        ret

// void *arena_alloc(u64 bytes): fresh memory, every byte 0xff.
        .global arena_alloc
arena_alloc:
        push2   x29, x30
        add     x0, x0, #63
        and     x0, x0, #~63
        mov     x10, x0
        bl      map
        mov     x9, #-1
        mov     x11, x0
1:      stp     x9, x9, [x11], #16
        subs    x10, x10, #16
        b.hi    1b
        pop2    x29, x30
        ret

// cpu_off: a worker's way out.
        .global cpu_off
cpu_off:
        mov     x0, #0
        mov     x8, #SYS_EXIT
        svc     #0

s_prompt:       .asciz  "PROMPT_TOKENS:"
s_gen:          .asciz  "GEN_TOKENS:"
s_h2:           .asciz  "H2_ROWS:"
s_nl:           .asciz  "\n"

        .bss
        .balign 16
scratch:        .space  256
h2stats:        .space  16
