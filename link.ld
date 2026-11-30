/* link.ld -- one flat image, linked at 0 and position-independent.
 * .text.boot comes first: the image's first bytes are the arm64 Image header,
 * and its first 2 KiB double as the exception vector table (boot.s).
 * .bss is not stored in the image; boot.s clears it. */
ENTRY(_start)
SECTIONS
{
    . = 0;
    .text   : { *(.text.boot) *(.text .text.*) }
    .rodata : { *(.rodata .rodata.*) }
    . = ALIGN(4096);
    __bss_start = .;
    .bss (NOLOAD) : { *(.bss .bss.*) }
    . = ALIGN(16);
    __bss_end = .;
    /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) *(.ARM.attributes) }
}
