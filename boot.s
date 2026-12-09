// ============================================================================
// boot.s -- from the loader's jump to kernel_main.
//
// The image starts with the arm64 Linux Image header, which U-Boot's
// booti and QEMU -kernel both recognise. Either enters at _start with the
// MMU off and the device tree in x0, at EL2 or EL1.
//
// The first 2 KiB of the image are also the exception vector table: both
// loaders place the image on a 2 MiB boundary (U-Boot because the header's
// flags say it may stay where it was loaded), so _start is a valid VBAR.
// Nothing runs below EL1, so only "current level, own stack" vectors can be
// taken: the four slots at 0x200 to 0x380. Boot code and strings fill the
// space between. Interrupts stay masked for the life of the image but for
// one, on the boot core: the LLM port's received bytes (drivers.s, D13).
//
//   _start           boot core: EL1, stack, .bss, UART, CPU check, MMU, kernel
//   secondary_entry  other cores (PSCI CPU_ON target), x0 = stack number
//
// Origin: written fresh, after alesha-pro/llm.asm 02-baremetal-os/boot.asm
// (MIT) in what it does: identity map with large blocks, a feature check that
// halts with a message, exceptions that print and halt.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"

        .section .text.boot, "ax"
        .global _start
_start: b       boot                            // also vector 0x000, never taken
        .long   0
        .quad   0                               // text offset
        .quad   __bss_end                       // memory the image needs (a size: linked at 0)
        .quad   0xa                             // little-endian, 4 KiB pages, load anywhere
        .quad   0, 0, 0
        .ascii  "ARM\x64"
        .long   0

boot:   msr     daifset, #0xf
        mov     x19, x0                         // device tree
        bl      el1
        adrl    x9, g_stacks
        add     sp, x9, #1 << STACK_SHIFT
        adrl    x9, __bss_start
        adrl    x10, __bss_end
1:      stp     xzr, xzr, [x9], #16
        cmp     x9, x10
        b.lo    1b
        bl      board_init
        mrs     x9, id_aa64isar0_el1
        ubfx    x10, x9, #44, #4                // sdot
        ubfx    x11, x9, #16, #4                // crc32
        cmp     x10, #0
        ccmp    x11, #0, #4, ne
        b.eq    2f
        adrl    x9, g_ttb                       // the map: one entry per GiB; the
        mov     x10, #MAP_RAM_LO
        mov     x11, #MAP_RAM_HI
        mov     x12, #0x701                     // device entries overwrite RAM's
        bl      map
        mov     x10, #MAP_DEV_LO
        mov     x11, #MAP_DEV_HI
        mov     x12, #0x405                     // block, device memory, accessed,
        movk    x12, #0x60, lsl #48             // never executable
        bl      map
        bl      mmu_on
        mov     x0, x19
        bl      kernel_main
2:      adr     x0, s_cpu
        bl      con_puts
        b       cpu_halt

// map: entries x10 up to x11 of the table x9 = attributes x12 | i GiB.
map:    orr     x13, x12, x10, lsl #30
        str     x13, [x9, x10, lsl #3]
        add     x10, x10, #1
        cmp     x10, x11
        b.lo    map
        ret

// secondary_entry: x0 = which stack. Ends in the pool (smp.s).
fn secondary_entry
        msr     daifset, #0xf
        mov     x19, x0
        bl      el1
        adrl    x9, g_stacks
        add     x10, x19, #1
        lsl     x10, x10, #STACK_SHIFT
        add     sp, x9, x10
        bl      mmu_on
        b       smp_enter

// el1: return at EL1 with FP usable, whichever level we were entered at.
el1:    mrs     x9, CurrentEL
        cmp     x9, #2 << 2
        b.ne    1f
        mov     x9, #1 << 31                    // EL1 is 64-bit; nothing trapped
        msr     hcr_el2, x9
        mov     x9, #0x33ff
        msr     cptr_el2, x9
        mov     x9, #3                          // EL1 may read the counter
        msr     cnthctl_el2, x9
        msr     cntvoff_el2, xzr
        .if     UART_LLM
        mov     x9, #0xf                        // EL1 may use the GIC's own registers
        msr     icc_sre_el2, x9
        .endif
        mov     x9, #0x0800                     // MMU and caches off at EL1
        movk    x9, #0x30d0, lsl #16
        msr     sctlr_el1, x9
        mov     x9, #0x3c5                      // EL1, own stack, interrupts masked
        msr     spsr_el2, x9
        adr     x9, 1f
        msr     elr_el2, x9
        eret
1:      mov     x9, #3 << 20
        msr     cpacr_el1, x9
        isb
        ret

// mmu_on: identity map from g_ttb, caches on, vectors at _start.
mmu_on: adrl    x9, g_ttb
        msr     ttbr0_el1, x9
        mov     x9, #0x04ff                     // attribute 0 normal, 1 device
        msr     mair_el1, x9
        mov     x9, #0x3519                     // 39-bit addresses from one table,
        movk    x9, #0x80, lsl #16              // cached shared walks, no upper half,
        movk    x9, #2, lsl #32                 // 40-bit physical
        msr     tcr_el1, x9
        adr     x9, _start
        msr     vbar_el1, x9
        isb
        tlbi    vmalle1
        dsb     nsh
        isb
        mov     x9, #0x1805                     // MMU, data and instruction caches
        movk    x9, #0x30d0, lsl #16
        msr     sctlr_el1, x9
        isb
        ret

        .org    0x200                           // exception at EL1
        b       trap
trap:   adr     x0, s_trap
        bl      con_puts
        mrs     x0, esr_el1                     // what
        bl      put_hex
        mrs     x0, elr_el1                     // where
        bl      put_hex
        mrs     x0, far_el1                     // touching which address
        bl      put_hex
        b       cpu_halt
        .org    0x280                           // the one interrupt
        b       llm_irq
s_trap: .asciz  "\ntrap: esr elr far"
s_cpu:  .asciz  "this CPU lacks sdot or crc32\n"
        .org    0x300
        b       trap
        .org    0x380                           // system error
        b       trap

        .bss
        .balign 4096
g_ttb:  .space  4096                            // translation table
        .global g_stacks
g_stacks:
        .space  MAX_CPUS << STACK_SHIFT
