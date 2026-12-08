#!/usr/bin/env python3
"""prof.py SRC DST: copy the lab tree SRC to DST with tick counters and the kernel's own bench added."""
import shutil, sys, os
src, dst = sys.argv[1:3]
if os.path.exists(dst):
    shutil.rmtree(dst)
shutil.copytree(src, dst, ignore=shutil.ignore_patterns("build*"))
def edit(path, pairs):
    s = open(dst + "/" + path).read()
    for old, new in pairs:
        assert s.count(old) == 1, (path, old[:50], s.count(old))
        s = s.replace(old, new)
    open(dst + "/" + path, "w").write(s)
tick = lambda op: '''        mrs     x9, cntpct_el0                  // PROF
        adrl    x10, g_prof
        ldr     x11, [x10, #56]
        %s     x11, x11, x9
        str     x11, [x10, #56]
''' % op
edit("smp.s", [
('''run:    stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x19, g_pool
''', '''run:    stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        mrs     x9, cntpct_el0                  // PROF: by kind of job
        mov     x10, #3
        cmp     x3, #2
        csel    x10, x3, x10, ls
        ubfx    x11, x3, #10, #3                // a matmul of either kind: by K
        add     x11, x11, #3
        and     x12, x3, #0xffffffff
        cmp     x12, #1024
        csel    x10, x11, x10, hs
        mov     x11, #3                         // the output layer: apart
        mov     x12, #10000
        ccmp    x2, x12, #0, hs
        csel    x10, x11, x10, hi
        mov     x11, #8                         // quantising: counted in par_rowq
        tst     x3, #3 << 33
        csel    x10, x11, x10, ne
        stp     x9, x10, [sp, #32]
        adrl    x19, g_pool
'''),
('''4:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
''', '''4:      ldp     x9, x10, [sp, #32]              // PROF
        mrs     x11, cntpct_el0
        sub     x11, x11, x9
        adrl    x12, g_prof
        ldr     x13, [x12, x10, lsl #3]
        add     x13, x13, x11
        str     x13, [x12, x10, lsl #3]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
'''),
("q_begin:\n", "q_begin:\n" + tick("sub")),
("q_end:  ldr     x30, [sp], #16\n", "q_end:\n" + tick("add") + "        ldr     x30, [sp], #16\n"),
('''g_pool: .space  64
''', '''g_pool: .space  64
        .global g_prof
g_prof: .space  9 * 8 + 56                      // PROF: ticks in attention, silu, quant_x, matmul, rowq by K, quantising; a spare
        .space  128                             // the prefill's
'''),
])
edit("kernel.s", [
('''8:      bl      timer_ns                        // prefill
        mov     x27, x0
''', '''8:      adrl    x9, g_prof                      // PROF
        .irp    o, 0, 16, 32, 48
        stp     xzr, xzr, [x9, #\\o]
        .endr
        bl      timer_ns                        // prefill
        mov     x27, x0
'''),
('''10:     bl      timer_ns
        sub     x27, x0, x27
''', '''10:     adrl    x9, g_prof                      // PROF: the prefill's ticks aside
        .irp    o, 0, 16, 32, 48
        ldp     x10, x11, [x9, #\\o]
        stp     x10, x11, [x9, #\\o + 128]
        stp     xzr, xzr, [x9, #\\o]
        .endr
        bl      timer_ns
        sub     x27, x0, x27
'''),
('''        ldr     x0, [x19, #CTX_MAX_SEQ]
        bl      put_u64
        mov     w0, #'\\n'
        bl      con_putc
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
''', '''        ldr     x0, [x19, #CTX_MAX_SEQ]
        bl      put_u64
        mov     w0, #'\\n'
        bl      con_putc
        adrl    x19, g_prof + 128               // PROF: prefill's row, then decode's
102:    ldr     x0, [x19], #8
        bl      put_u64
        mov     w0, #' '
        bl      con_putc
        tst     x19, #63
        b.ne    102b
        mov     w0, #'\\n'
        bl      con_putc
        adrl    x9, g_prof + 192
        cmp     x19, x9
        b.ne    103f
        adrl    x19, g_prof
        b       102b
103:    bl      rqbench
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// PROF rqbench: the row-scaled kernel alone, eight rows whose weights stay in
// the cache, 4000 times for each of t_rqb's K and n: ticks.
rqbench:
        stp     x29, x30, [sp, #-320]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        adrl    x19, g_ctx
        adr     x20, t_rqb
1:      ldp     x21, x22, [x20], #16
        cbz     x21, 3f
        mrs     x23, cntpct_el0
        mov     x24, #4000
2:      ldr     x0, [x19, #CTX_LAYERS]
        add     x1, sp, #64
        mov     x2, x21
        mov     x3, #0
        mov     x4, #1
        mov     x5, x22
        mov     x6, #32
        mov     x7, #4
        bl      rowq_range
        subs    x24, x24, #1
        b.ne    2b
        mrs     x0, cntpct_el0
        sub     x0, x0, x23
        bl      put_u64
        mov     w0, #' '
        bl      con_putc
        b       1b
3:      mov     w0, #'\\n'
        bl      con_putc
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #320
        ret
        .balign 8
t_rqb:  .quad   1024, 4, 1024, 8, 2048, 8, 3072, 4, 3072, 8, 1024, 1, 1024, 2, 3072, 1, 0, 0
'''),
])
