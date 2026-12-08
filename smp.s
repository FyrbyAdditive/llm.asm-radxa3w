// ============================================================================
// smp.s -- the cores and the work they share.
//
// Pool (this part is also linked into the Linux test driver, which starts
// its threads itself and enters smp_worker on each):
//   void par_matmul(const void *W, const float *x, float *out, u64 M, u64 K,
//                   u64 n, u64 stride)
//                  out = W x, all M rows, on every active core, for n
//                  vectors: x and out of each are stride bytes after the
//                  one before. The vectors are quantised first, on every
//                  active core too
//   void par_attn(u64 kv_base, u64 pos, u64 n_kv_heads)
//                  attention for every kv head's query heads, on every
//                  active core
//   void par_silu(float *gate, const float *up, u64 n)
//                  gate = silu(gate) * up, on every active core
//   void par_rowq(const s8 *Wn, const float *S, const float *x, float *out,
//                 u64 N, u64 K, u64 n, u64 stride)
//                  out = W x from a row-scaled copy (engine/rowq.s), all N
//                  rows, for n vectors, on every active core and, on the
//                  board, the NPU (npu.s)
//   void par_rowq_add(the same)
//                  out += W x
//   void par_head2(const float *x, float *out)
//                  the output layer for a greedy pick (engine/head2.s): out's
//                  largest is the logits' largest, in the same place
//   void par_head2_rows(void)
//                  the output layer's coarse copy, after head2_init
//   void smp_worker(u64 thread)      a core's loop; does not return
//   void smp_stop(void)              every worker leaves through cpu_off
//
// Bring-up (section .text.init; left out of the test driver's link):
//   u64  smp_init(u64 max_threads)   wake the other cores; 0 means all of
//                                    them. Returns how many are online.
//   smp_enter                        where boot.s sends a woken core
//   g_online                         u32, cores in the pool
//
// Imports: quant_x, matmul_range, matmul_banks, matmul_list, attn_range, silu_mul, head2_prep,
// head2_range, head2_scan, head2_rows and g_h2, rowq_max, rowq_scales, rowq_digits,
// rowq_blank, rowq_range and g_rqp (engine); on the board npu_plan, npu_go, npu_wait and
// npu_fin (npu.s); cpu_off (the
// caller's way to end a core: PSCI CPU_OFF in the image); for bring-up psci, timer_ns,
// secondary_entry and g_cpus.
//
// Bring-up follows upstream's sequence on ARM's interfaces. The cores are the
// /cpus nodes of the device tree (upstream: the ACPI MADT); the one whose
// affinity is ours is skipped; each other is woken with PSCI CPU_ON
// (upstream: INIT-SIPI-SIPI) on a stack of its own, takes the next thread
// number as it arrives, and joins the pool. The boot core waits until all
// have arrived, or 150 ms.
//
// The pool is upstream's, without locks. The boot core writes the job, bumps
// a generation counter and sends an event. Each worker waits on the counter,
// asleep in wfe between looks where upstream spins (/bench on the board is
// no slower for it),
// runs its share, and writes the generation it served to a flag of its own.
// The boot core runs share 0 and then waits for every flag. Thread t of n
// takes rows ceil(t M / n) up to ceil((t + 1) M / n). A row's result does not
// depend on which core computes it, so output is the same at any n. A matmul
// of one vector on four cores is split another way, not upstream's: by the
// memory bank a row's weights lie in (matmul_banks, engine/matmul.s).
//
// Two jobs are not upstream's: it quantises a matmul's input and applies
// SiLU on the calling core. Here each is a job of its own (K = 2 and K = 1),
// because on the RK3566 the calling core spent most of that time fetching
// lines the other cores had just written; a core now mostly reads its own.
//
// Origin: after alesha-pro/llm.asm 02-baremetal-os/smp.asm (MIT): the same
// pool, partition and job layout (K = 0 marks an attention job), written for
// ARM's weaker memory ordering with ldaddal / ldar / stlr. See NOTICE.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"

// g_pool: the job and its generation, on one 64-byte line
        .equ    POOL_GEN, 0                     // u32, bumped to publish a job
        .equ    POOL_STOP, 4                    // u32, set to end the workers
        .equ    POOL_THREADS, 8                 // active threads, 0 or 1: none but the caller
        .equ    POOL_A, 16                      // W, kv_base, gate, or a vector's x
        .equ    POOL_B, 24                      // out, pos, up, or the vector's number
        .equ    POOL_M, 32                      // rows; kv heads, fours of values, blocks
        .equ    POOL_K, 40                      // row length; 0 attention, 1 silu, 2 quantising; the
                                                // output layer's 3 first pass, 4 listed rows, 5 copy;
                                                // with bit 32 a row-scaled matmul's row length, bit
                                                // 33 its vectors' maxima, 34 their digits, 38 the
                                                // NPU's sums
        .equ    POOL_N, 48                      // vectors
        .equ    POOL_STRIDE, 56                 // bytes from one vector's out to the next's

        .text

// ----------------------------------------------------------------------------
// void par_matmul(const void *W, const float *x, float *out, u64 M, u64 K,
//                 u64 n, u64 stride)
// Each vector is quantised first, a job of its own: thread t of n takes its
// 32-value blocks as it would rows.
// ----------------------------------------------------------------------------
fn par_matmul
        stp     x29, x30, [sp, #-80]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        mov     x19, x0
        mov     x20, x2
        mov     x21, x3
        mov     x22, x4
        mov     x23, x5
        mov     x24, x6
        mov     x25, x1
        mov     x26, #0
1:      mov     x0, x25                         // a job a vector: its blocks
        mov     x1, x26
        lsr     x2, x22, #5
        mov     x3, #2
        bl      run
        add     x25, x25, x24
        add     x26, x26, #1
        cmp     x26, x23
        b.lo    1b
        mov     x0, x19
        mov     x1, x20
        mov     x2, x21
        mov     x3, x22
        mov     x4, x23
        mov     x5, x24
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #80
        b       run

// ----------------------------------------------------------------------------
// void par_rowq_add(the same): out += W x.
// void par_rowq(const s8 *Wn, const float *S, const float *x, float *out,
//               u64 N, u64 K, u64 n, u64 stride)
// The vectors are quantised first, in three steps: each core's largest |x|
// of its sixteens of values, the scales from those, the digits. Then the
// rows, in eights; a decode step's are shared out by the 16 KiB quarter of
// memory their weights start in (rowq_range), a prompt batch's evenly.
//
// On the board the NPU takes the matrix's first rows at the same time, as
// many as npu_go says, and the cores the rest; when both are done the cores
// turn its sums into results, in fours of rows (job bit 38). If it does not
// answer, the cores compute its rows as well. With NPU_CHECK=1, the board's
// verification build, the cores compute every row and each of the NPU's
// results is compared with theirs (npu.s).
// ----------------------------------------------------------------------------
fn par_rowq_add
        mov     x8, #1
        b       par_rowq0
fn par_rowq
        mov     x8, #0
par_rowq0:
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x19, x0
        mov     x27, x1
        mov     x21, x2
        mov     x22, x3
        mov     x23, x4
        mov     x24, x5
        mov     x25, x6
        mov     x26, x7
        mov     x28, x8
        .ifdef  BOARD_RADXA3W
        mov     x0, x23                         // the NPU's share, and where its
        mov     x1, x24                         // copy of the digits goes
        mov     x2, x25
        bl      npu_plan
        .endif
        mov     x0, x21                         // each core's largest |x|,
        mov     x1, #0
        lsr     x2, x24, #4
        mov     x3, #1 << 33
        mov     x4, x25
        mov     x5, x26
        bl      run
        mov     x0, x25                         // the scales,
        bl      rowq_scales
        mov     x0, x21                         // and the digits
        mov     x1, #0
        lsr     x2, x24, #4
        mov     x3, #1 << 34
        mov     x4, x25
        mov     x5, x26
        bl      run
        mov     x20, x25
1:      tst     x20, #3                         // no vector: zeros
        b.eq    2f
        mov     x0, x20
        mov     x1, x24
        bl      rowq_blank
        add     x20, x20, #1
        b       1b
2:      adrl    x21, g_rqp
        .ifdef  BOARD_RADXA3W
        bl      npu_go                          // the NPU has the first x20 rows
        mov     x20, x0
        .ifdef  NPU_CHECK
        mov     x0, x22
        mov     x1, x20
        mov     x2, x25
        mov     x3, x26
        bl      npu_check0
        stp     x27, x28, [x21]
        mov     x0, x19
        mov     x1, x22
        lsr     x2, x23, #3
        .else
        add     x10, x27, x20, lsl #2           // and the cores the rest
        stp     x10, x28, [x21]
        madd    x0, x20, x24, x19
        add     x1, x22, x20, lsl #2
        sub     x2, x23, x20
        lsr     x2, x2, #3
        .endif
        .else
        stp     x27, x28, [x21]
        mov     x0, x19
        mov     x1, x22
        lsr     x2, x23, #3                     // eights of rows
        .endif
        orr     x3, x24, #1 << 32
        mov     x4, x25
        mov     x5, x26
        bl      run
        .ifdef  BOARD_RADXA3W
        cbz     x20, 4f
        stp     x27, x28, [x21]
        bl      npu_wait
        cbnz    x0, 3f
        .ifdef  NPU_CHECK
        mov     x0, #NPU_T                      // its sums to a place of their own,
        lsl     x5, x20, #2                     // and compared
        .else
        mov     x0, x22                         // its sums into out, in fours of rows
        mov     x5, x26
        .endif
        mov     x1, #0
        lsr     x2, x20, #2
        mov     x3, #1 << 38
        mov     x4, x25
        bl      run
        .ifdef  NPU_CHECK
        mov     x0, x22
        mov     x1, x20
        mov     x2, x25
        mov     x3, x26
        bl      npu_check1
        .endif
        b       4f
3:
        .ifndef NPU_CHECK
        mov     x0, x19                         // it did not answer: its rows on the cores
        mov     x1, x22
        lsr     x2, x20, #3
        orr     x3, x24, #1 << 32
        mov     x4, x25
        mov     x5, x26
        bl      run
        .endif
4:
        .endif
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

// ----------------------------------------------------------------------------
// void par_head2(const float *x, float *out)
// ----------------------------------------------------------------------------
fn par_head2
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x20, x1
        adrl    x19, g_h2
        mov     x1, #0                          // quantised as for the kernel,
        ldr     x2, [x19, #8]
        lsr     x2, x2, #5
        mov     x3, #2
        bl      run
        bl      head2_prep                      // and from that to 15 bits
        mov     x0, x20                         // the first pass, every four of rows
        ldr     x2, [x19]
        lsr     x2, x2, #2
        mov     x3, #3
        bl      run
        mov     x0, x20
        bl      head2_scan
        mov     x2, x0                          // the rows listed, by the kernel
        mov     x0, x20
        mov     x3, #4
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        b       run

// ----------------------------------------------------------------------------
// void par_head2_rows(void)
// ----------------------------------------------------------------------------
fn par_head2_rows
        adrl    x9, g_h2
        ldr     x2, [x9]                        // N: its fours of rows
        lsr     x2, x2, #2
        mov     x3, #5
        b       run

// ----------------------------------------------------------------------------
// void par_silu(float *gate, const float *up, u64 n)
// The job's rows are vectors of four values.
// ----------------------------------------------------------------------------
fn par_silu
        lsr     x2, x2, #2
        mov     x3, #1
        b       run

// ----------------------------------------------------------------------------
// void par_attn(u64 kv_base, u64 pos, u64 n_kv_heads)
// ----------------------------------------------------------------------------
fn par_attn
        mov     x3, #0
        // falls through

// run: publish the job (x0, x1, M x2, K x3, and for a matmul n x4, stride
// x5), do share 0, wait for the rest.
run:    stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        adrl    x19, g_pool
        stp     x0, x1, [x19, #POOL_A]
        stp     x2, x3, [x19, #POOL_M]
        stp     x4, x5, [x19, #POOL_N]
        ldr     x9, [x19, #POOL_THREADS]
        mov     w20, #0
        cmp     x9, #1
        b.ls    1f                              // alone: nobody to tell
        mov     w20, #1
        ldaddal w20, w20, [x19]
        add     w20, w20, #1                    // the new generation
        sev                                     // wake the others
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
        mov     x14, x0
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
        cmp     x12, #2
        b.hi    4f
        cmp     x12, #1
        b.eq    3f
        mov     x2, x3
        mov     x3, x4
        b.hi    quant_x                         // (x, vector, first, last)
        b       attn_range                      // (kv_base, pos, first, last)
4:      cmp     x12, #5
        b.hi    41f
        b.eq    7f
        cmp     x12, #4
        b.eq    6f
        mov     x1, x3                          // the output layer's first pass:
        mov     x2, x4                          // (out, q0, q1, thread)
        mov     x3, x14
        b       head2_range
6:      mov     x5, x4                          // its listed rows:
        mov     x4, x3                          // (E, out, K, list, c0, c1)
        mov     x1, x0
        adrl    x9, g_h2
        ldr     x0, [x9, #16]
        ldr     x2, [x9, #8]
        ldr     x3, [x9, #24]
        b       matmul_list
7:      mov     x0, x3                          // its coarse copy's rows, once:
        mov     x1, x4                          // (q0, q1, thread)
        mov     x2, x14
        b       head2_rows
41:
        .ifdef  BOARD_RADXA3W
        tbnz    x12, #38, 10f
        .endif
        tbnz    x12, #32, 8f
        tst     x12, #3 << 33
        b.ne    9f
        mov     x2, x12
        ldp     x5, x6, [x9, #POOL_N]
        cmp     x5, #1                          // one vector on four cores is
        ccmp    x10, #4, #0, eq                 // shared out by memory bank
        b.ne    matmul_range                    // (W, out, K, first, last, n, stride)
        mov     x3, x14
        mov     x4, x11
        b       matmul_banks                    // (W, out, K, thread, M)
8:      ldp     x5, x6, [x9, #POOL_N]           // row-scaled: (Wn, out, K, g0, g1, n, stride, thread)
        and     x2, x12, #0xffffffff
        mov     x7, #4
        cmp     x5, #1                          // one vector on four cores is
        ccmp    x10, #4, #0, eq                 // shared out by memory bank
        b.ne    rowq_range
        mov     x3, #0
        mov     x4, x11
        mov     x7, x14
        b       rowq_range
9:      mov     x1, x3                          // its vectors: (x, c0, c1, n, stride, thread)
        mov     x2, x4
        ldp     x3, x4, [x9, #POOL_N]
        mov     x5, x14
        tbnz    x12, #34, rowq_digits
        b       rowq_max
        .ifdef  BOARD_RADXA3W
10:     mov     x1, x3                          // the NPU's sums: (out, q0, q1, n, stride)
        mov     x2, x4
        ldp     x3, x4, [x9, #POOL_N]
        b       npu_fin
        .endif
3:      add     x0, x0, x3, lsl #4
        add     x1, x1, x3, lsl #4
        sub     x2, x4, x3
        lsl     x2, x2, #2
        b       silu_mul                        // (gate, up, n)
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
        wfe                                     // asleep until a job's sev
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
        sev
        ret

// ----------------------------------------------------------------------------
// u64 smp_init(u64 max_threads)
// x19 limit, x21 our affinity, x22 cursor in g_cpus, x23 cores left to look
// at, x24 cores that should be online once all have arrived.
// ----------------------------------------------------------------------------
        .section .text.init, "ax"
fn smp_init
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x0
        adrl    x20, g_online
        mov     w24, #1
        str     w24, [x20]
        cmp     x19, #1
        b.eq    4f                              // one thread asked for: wake nobody
        mrs     x21, mpidr_el1
        and     x21, x21, #0xffffff
        adrl    x22, g_cpus
        ldr     x23, [x22], #8
1:      cbz     x23, 2f
        cmp     x24, #MAX_CPUS
        ccmp    x24, x19, #4, lo                // stop at the limit, if there is one
        b.eq    2f
        ldr     x1, [x22], #8
        sub     x23, x23, #1
        cmp     x1, x21
        b.eq    1b                              // that is us
        mov     w0, #3                          // CPU_ON(affinity, entry, stack number)
        movk    w0, #0xc400, lsl #16
        adr     x2, secondary_entry
        mov     x3, x24
        bl      psci
        cbnz    x0, 1b
        add     x24, x24, #1
        b       1b
2:      bl      timer_ns
        mov     x23, x0
3:      ldar    w9, [x20]
        cmp     x9, x24
        b.hs    4f
        bl      timer_ns
        sub     x0, x0, x23
        ldr     x9, k_wait
        cmp     x0, x9
        b.lo    3b
4:      ldar    w0, [x20]
        adrl    x9, g_pool
        str     x0, [x9, #POOL_THREADS]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// smp_enter: a woken core, on its own stack, MMU on. Takes the next thread
// number and becomes a worker.
fn smp_enter
        adrl    x9, g_online
        mov     w0, #1
        ldaddal w0, w0, [x9]
        b       smp_worker

        .balign 8
k_wait: .quad   150000000                       // ns

        .bss
        .balign 64
        .global g_online
g_online:
        .space  64
g_pool: .space  64
g_done: .space  MAX_CPUS * 64                   // one line per thread
