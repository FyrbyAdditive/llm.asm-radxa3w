// ============================================================================
// fdt.s -- what the image needs from the device tree, in one pass.
//
//   void fdt_scan(const void *dtb)
//   void mem_exclude(u64 base, u64 size)     add a range the arena must avoid
//
// Results (all zero if there is no device tree):
//   g_ram       count, then (base, size) of each /memory range, up to 8
//   g_excl      count, then (base, size) of each range not to use, up to 32:
//               the tree itself, its reservation map, /reserved-memory
//   g_cpus      count, then the MPIDR affinity of each /cpus/cpu@ node, up to 64
//   g_bootargs  /chosen bootargs, or 0
//   g_initrd    /chosen linux,initrd-start and -end
//   g_psci_smc  1 if /psci method is "smc", 0 for "hvc"
//
// A flattened tree is big-endian: a header, a reservation map of (base, size)
// pairs ending in (0, 0), and a stream of tokens: BEGIN_NODE name, PROP
// length name-offset value, END_NODE, NOP, END, each padded to 4 bytes.
// The root node is depth 1.
//
// Origin: written fresh from the Devicetree Specification. Upstream reads
// the same facts from Multiboot and ACPI.
// ============================================================================

        .arch   armv8.2-a+dotprod
        .include "macros.inc"
        .include "board.inc"

        .equ    MAX_RAM, 8
        .equ    MAX_EXCL, 32

// pat "text": a pattern for `is`, its length and then its bytes. A pattern
// that must match a whole name includes the name's NUL.
.macro  pat text
        .byte   2f - 1f
1:      .ascii  "\text"
2:
.endm

        .text

// void mem_exclude(u64 base, u64 size)
fn mem_exclude
        adrl    x9, g_excl
        mov     x10, #MAX_EXCL
// pair_add: append (x0, x1) to the list x9 unless it holds x10 pairs. Uses x11.
pair_add:
        ldr     x11, [x9]
        cmp     x11, x10
        b.hs    1f
        add     x11, x11, #1
        str     x11, [x9]
        add     x9, x9, x11, lsl #4
        stp     x0, x1, [x9, #-8]
1:      ret

// void fdt_scan(const void *dtb)
// x19 cursor, x20 strings, x21 depth, x22 kind of the depth-2 node (index
// into p_nodes, from 1; 0 for any other), x23 set in a /cpus/cpu@ node,
// x25, x26 the root's #address-cells and #size-cells, x27 those of /cpus,
// x28 the property's name; x2, x3 its value and length.
fn fdt_scan
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x24, x0
        cbz     x0, 9f
        ldp     w9, w1, [x24]                   // magic, total size
        rev     w9, w9
        ldr     w10, k_magic
        cmp     w9, w10
        b.ne    9f
        rev     w1, w1
        bl      mem_exclude                     // the tree itself
        ldr     w9, [x24, #16]
        rev     w9, w9
        add     x19, x24, x9                    // reservation map
1:      ldp     x0, x1, [x19], #16
        rev     x0, x0
        rev     x1, x1
        orr     x9, x0, x1
        cbz     x9, 2f
        bl      mem_exclude
        b       1b
2:      ldp     w9, w10, [x24, #8]
        rev     w9, w9
        rev     w10, w10
        add     x19, x24, x9                    // tokens
        add     x20, x24, x10                   // names of properties
        mov     x21, #0
        mov     x22, #0
        mov     w25, #2
        mov     w26, #1
        mov     w27, #1

next:   ldr     w9, [x19], #4
        rev     w9, w9
        cmp     w9, #4
        b.eq    next                            // NOP
        cmp     w9, #2
        b.eq    end
        b.hi    prop3
        cbz     w9, 9f

        add     x21, x21, #1                    // BEGIN_NODE
        cmp     x21, #2
        b.ne    3f
        adr     x1, p_nodes                     // which top-level node is this
        mov     x22, #0
1:      ldrb    w9, [x1]
        cbz     w9, 2f
        add     x22, x22, #1
        mov     x0, x19
        bl      is
        b.ne    1b
        b       3f
2:      mov     x22, #0
3:      mov     x0, x19
        adr     x1, p_cpu
        bl      is
        cset    w23, eq
4:      ldrb    w9, [x19], #1                   // step over the name
        cbnz    w9, 4b
        add     x19, x19, #3
        and     x19, x19, #~3
        b       next

end:    cmp     x21, #2                         // END_NODE
        csel    x22, xzr, x22, eq
        subs    x21, x21, #1
        b.ne    next
        b       9f

prop3:  cmp     w9, #3                          // PROP; anything else ends the scan
        b.ne    9f
        ldp     w3, w10, [x19], #8
        rev     w3, w3
        rev     w10, w10
        add     x28, x20, x10
        mov     x2, x19
        add     x19, x19, x3
        add     x19, x19, #3
        and     x19, x19, #~3
        cmp     x21, #2
        b.eq    depth2
        b.hi    depth3

        adr     x1, p_ac                        // the root's own properties
        bl      isn
        b.ne    1f
        mov     w0, #1
        bl      cells
        mov     w25, w0
1:      adr     x1, p_sc
        bl      isn
        b.ne    next
        mov     w0, #1
        bl      cells
        mov     w26, w0
        b       next

depth2: cmp     x22, #1                         // /memory, with or without an
        ccmp    x22, #6, #4, ne                 // address in its name: reg
        b.ne    1f
        adrl    x15, g_ram
        mov     x16, #MAX_RAM
        b       ranges
1:      cmp     x22, #2                         // /chosen
        b.ne    3f
        adr     x1, p_bootargs
        bl      isn
        b.ne    2f
        adrl    x9, g_bootargs
        str     x2, [x9]
2:      adrl    x15, g_initrd
        adr     x1, p_initrd_start
        bl      isn
        b.eq    21f
        add     x15, x15, #8
        adr     x1, p_initrd_end
        bl      isn
        b.ne    next
21:     lsr     w0, w3, #2                      // one or two cells
        bl      cells
        str     x0, [x15]
        b       next
3:      cmp     x22, #4                         // /cpus: #address-cells
        b.ne    4f
        adr     x1, p_ac
        bl      isn
        b.ne    next
        mov     w0, #1
        bl      cells
        mov     w27, w0
        b       next
4:      cmp     x22, #5                         // /psci: method
        b.ne    next
        adr     x1, p_method
        bl      isn
        b.ne    next
        ldrb    w9, [x2]
        cmp     w9, #'s'
        cset    w9, eq
        adrl    x10, g_psci_smc
        str     w9, [x10]
        b       next

depth3: cmp     x21, #3
        b.ne    next
        cmp     x22, #3                         // /reserved-memory/*: reg
        b.ne    1f
        adrl    x15, g_excl
        mov     x16, #MAX_EXCL
        b       ranges
1:      cmp     x22, #4                         // /cpus/cpu@*: reg
        ccmp    w23, #0, #4, eq
        b.eq    next
        adr     x1, p_reg
        bl      isn
        b.ne    next
        mov     w0, w27
        bl      cells
        adrl    x9, g_cpus
        ldr     x10, [x9]
        cmp     x10, #MAX_CPUS
        b.hs    next
        add     x10, x10, #1
        str     x10, [x9]
        str     x0, [x9, x10, lsl #3]
        b       next

// ranges: if the property is "reg", append its (base, size) pairs to the
// list x15, which holds at most x16.
ranges: adr     x1, p_reg
        bl      isn
        b.ne    next
1:      add     w9, w25, w26
        lsl     x9, x9, #2
        cmp     x3, x9
        b.lo    next
        mov     w0, w25
        bl      cells
        mov     x13, x0
        mov     w0, w26
        bl      cells
        mov     x1, x0
        mov     x0, x13
        mov     x9, x15
        mov     x10, x16
        bl      pair_add
        b       1b

9:      ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

// cells: x0 = the next w0 big-endian cells of the value, as one number.
// Moves x2 on and shortens x3. Uses x11, x12.
cells:  mov     x11, #0
1:      cbz     w0, 2f
        ldr     w12, [x2], #4
        rev     w12, w12
        orr     x11, x12, x11, lsl #32
        sub     w0, w0, #1
        sub     x3, x3, #4
        b       1b
2:      mov     x0, x11
        ret

// isn: is, on the property's name.
// is: Z set if the string x0 starts with the pattern x1. Leaves x1 after the
// pattern. Uses x9-x12.
isn:    mov     x0, x28
is:     ldrb    w10, [x1], #1
        mov     w12, #0
1:      cbz     w10, 2f
        ldrb    w9, [x0], #1
        ldrb    w11, [x1], #1
        eor     w9, w9, w11
        orr     w12, w12, w9
        sub     w10, w10, #1
        b       1b
2:      cmp     w12, #0
        ret

        .section .rodata
        .balign 4
k_magic:        .word   0xd00dfeed
p_nodes:        pat     "memory@"               // 1
                pat     "chosen\0"              // 2
                pat     "reserved-memory\0"     // 3
                pat     "cpus\0"                // 4
                pat     "psci\0"                // 5
                pat     "memory\0"              // 6
                .byte   0
p_cpu:          pat     "cpu@"
p_reg:          pat     "reg\0"
p_ac:           pat     "#address-cells\0"
p_sc:           pat     "#size-cells\0"
p_bootargs:     pat     "bootargs\0"
p_initrd_start: pat     "linux,initrd-start\0"
p_initrd_end:   pat     "linux,initrd-end\0"
p_method:       pat     "method\0"

        .bss
        .balign 8
        .global g_ram, g_excl, g_cpus, g_bootargs, g_initrd, g_psci_smc
g_ram:          .space  8 + MAX_RAM * 16
g_excl:         .space  8 + MAX_EXCL * 16
g_cpus:         .space  8 + MAX_CPUS * 8
g_bootargs:     .space  8
g_initrd:       .space  16
g_psci_smc:     .space  8
