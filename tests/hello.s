// hello.s -- M0 toolchain check: arm64 Image that prints on QEMU virt's PL011
// and powers off through PSCI. Replaced by boot.s in M3.
        .arch   armv8.2-a+dotprod
        .text
        .global _start
_start: b       1f                      // arm64 Image header
        .long   0
        .quad   0                       // text offset
        .quad   _end - _start           // image size
        .quad   0xa                     // little-endian, 4K pages, load anywhere
        .quad   0, 0, 0
        .ascii  "ARM\x64"
        .long   0
1:      adr     x1, msg
        mov     x2, #0x09000000         // virt PL011 data register
2:      ldrb    w3, [x1], #1
        cbz     w3, 3f
        str     w3, [x2]
        b       2b
3:      mov     w0, #0x84000000         // PSCI SYSTEM_OFF
        add     w0, w0, #8
        hvc     #0
4:      wfi
        b       4b
msg:    .asciz  "hello from llm.asm-pi (BOARD=virt)\r\n"
        .balign 8
_end:
