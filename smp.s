// ============================================================================
// smp.s -- the cores and the work they share.
//
// Pool (this part is also linked into the Linux test driver, which starts
// its threads itself and enters smp_worker on each):
//   void par_matmul(const void *W, const float *x, float *out, u64 M, u64 K)
//                  out = W x, all M rows, on every active core
//   void par_attn(u64 kv_base, u64 pos, u64 n_heads)
//                  attention for every head, on every active core
//   void smp_worker(u64 thread)      a core's loop; does not return
//   void smp_stop(void)              every worker leaves through cpu_off
//
// Imports: quant_x, matmul_range, attn_range (engine), cpu_off (the caller's
// way to end a core: PSCI CPU_OFF in the image).
//
// The pool is upstream's: no locks and no sleeping. The boot core writes the
// job, then bumps a generation counter. Each worker spins on the counter,
// runs its share, and writes the generation it served to a flag of its own.
// The boot core runs share 0 and then waits for every flag. Thread t of n
// takes rows ceil(t M / n) up to ceil((t + 1) M / n). A row's result does not
// depend on which core computes it, so output is the same at any n.
//
// Origin: after alesha-pro/llm.asm 02-baremetal-os/smp.asm (MIT): the same
// pool, partition and job layout (K = 0 marks an attention job), written for
// ARM's weaker memory ordering with ldaddal / ldar / stlr. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"

        .equ    MAX_CPUS, 64

// g_pool: the job and its generation, on one 64-byte line
        .equ    POOL_GEN, 0                     // u32, bumped to publish a job
        .equ    POOL_STOP, 4                    // u32, set to end the workers
        .equ    POOL_THREADS, 8                 // active threads, 0 or 1: none but the caller
        .equ    POOL_A, 16                      // W, or kv_base
        .equ    POOL_B, 24                      // out, or pos
        .equ    POOL_M, 32                      // rows, or heads
        .equ    POOL_K, 40                      // row length, or 0 for attention

        .text

// ----------------------------------------------------------------------------
// void par_matmul(const void *W, const float *x, float *out, u64 M, u64 K)
// The vector is quantised once, here, before any core starts on the rows.
// ----------------------------------------------------------------------------
fn par_matmul
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        mov     x19, x0
        mov     x20, x2
        mov     x21, x3
        mov     x22, x4
        mov     x0, x1
        mov     x1, x4
        bl      quant_x
        mov     x0, x19
        mov     x1, x20
        mov     x2, x21
        mov     x3, x22
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        b       run

// ----------------------------------------------------------------------------
// void par_attn(u64 kv_base, u64 pos, u64 n_heads)
// ----------------------------------------------------------------------------
fn par_attn
        mov     x3, #0
        // falls through

// run: publish the job (x0, x1, M x2, K x3), do share 0, wait for the rest.
run:    stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x19, g_pool
        stp     x0, x1, [x19, #POOL_A]
        stp     x2, x3, [x19, #POOL_M]
        ldr     x9, [x19, #POOL_THREADS]
        mov     w20, #0
        cmp     x9, #1
        b.ls    1f                              // alone: nobody to tell
        mov     w20, #1
        ldaddal w20, w20, [x19]
        add     w20, w20, #1                    // the new generation
1:      mov     x0, #0
        bl      share
        ldr     x9, [x19, #POOL_THREADS]
        adrl    x10, g_done
        mov     x11, #1
2:      cmp     x11, x9                         // wait for threads 1 .. n - 1
        b.hs    4f
        add     x12, x10, x11, lsl #6
3:      ldar    w13, [x12]
        cmp     w13, w20
        b.eq    31f
        yield
        b       3b
31:     add     x11, x11, #1
        b       2b
4:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// share: run thread x0's part of the job.
share:  adrl    x9, g_pool
        ldr     x10, [x9, #POOL_THREADS]
        cmp     x10, #0
        csinc   x10, x10, xzr, ne               // n, at least 1
        ldp     x11, x12, [x9, #POOL_M]         // M, K
        sub     x13, x10, #1
        madd    x3, x0, x11, x13
        udiv    x3, x3, x10                     // first = ceil(t M / n)
        add     x0, x0, #1
        madd    x4, x0, x11, x13
        udiv    x4, x4, x10                     // last = ceil((t + 1) M / n)
        cmp     x0, x10
        csel    x4, x11, x4, eq                 // the last thread ends at M
        cmp     x4, x3
        b.ls    1f
        ldp     x0, x1, [x9, #POOL_A]
        cbz     x12, 2f
        mov     x2, x12
        b       matmul_range                    // (W, out, K, first, last)
2:      mov     x2, x3
        mov     x3, x4
        b       attn_range                      // (kv_base, pos, first, last)
1:      ret

// ----------------------------------------------------------------------------
// void smp_worker(u64 thread)
// ----------------------------------------------------------------------------
fn smp_worker
        mov     x19, x0
        adrl    x20, g_pool
        adrl    x22, g_done
        add     x22, x22, x19, lsl #6
        mov     w21, #0                         // the generation last served
1:      ldar    w9, [x20]
        cmp     w9, w21
        b.ne    2f
        yield
        b       1b
2:      mov     w21, w9
        ldr     w9, [x20, #POOL_STOP]
        cbnz    w9, cpu_off
        ldr     x9, [x20, #POOL_THREADS]
        cmp     x19, x9
        b.hs    3f                              // not in use for this job
        mov     x0, x19
        bl      share
3:      stlr    w21, [x22]
        b       1b

// ----------------------------------------------------------------------------
// void smp_stop(void)
// ----------------------------------------------------------------------------
fn smp_stop
        adrl    x9, g_pool
        mov     w10, #1
        str     w10, [x9, #POOL_STOP]
        ldaddal w10, w10, [x9]
        ret

        .bss
        .balign 64
g_pool: .space  64
g_done: .space  MAX_CPUS * 64                   // one line per thread
