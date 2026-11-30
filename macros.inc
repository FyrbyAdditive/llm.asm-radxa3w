// macros.inc -- the only macros in the tree (docs/DESIGN.md, section 3).

// fn name: start an exported routine.
.macro  fn name
        .global \name
\name:
.endm

// adrl reg, sym: address of a symbol that may be more than 1 MiB away (.bss).
// Symbols in .text and .rodata are within reach of a plain adr.
.macro  adrl reg, sym
        adrp    \reg, \sym
        add     \reg, \reg, :lo12:\sym
.endm

.macro  push2 a, b
        stp     \a, \b, [sp, #-16]!
.endm

.macro  pop2 a, b
        ldp     \a, \b, [sp], #16
.endm
