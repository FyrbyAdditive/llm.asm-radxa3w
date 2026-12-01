// board.inc -- what differs between the two targets and is not in the device
// tree. Assemble with --defsym BOARD_RPI5=1 for the Raspberry Pi 5; the
// default is QEMU's virt machine, the test double. QEMU 8.2.2 gives virt one
// PL011, so BOARD_VIRT_LLM=1 builds the same image with that UART as the LLM
// port and no console (docs/DESIGN.md, D8). A UART at 0 is absent.
//
// MAP_*: the translation table has one entry per GiB. Entries RAM_LO up to
// RAM_HI are normal memory, DEV_LO up to DEV_HI device memory, the rest
// unmapped.

        .ifdef  BOARD_RPI5
        .equ    UART_CON, 0x107d001000          // debug connector PL011 (to confirm in M5)
        .equ    UART_LLM, 0x1f00030000          // RP1 UART0, header pins 8 and 10 (to confirm in M5)
        .equ    UART_LLM_CLK, 48000000          // its clock in Hz (to confirm in M5)
        .equ    MAP_RAM_LO, 0                   // RAM below 0x10_0000_0000
        .equ    MAP_RAM_HI, 64
        .equ    MAP_DEV_LO, 64                  // SoC peripherals and RP1 above it
        .equ    MAP_DEV_HI, 128
        .else
        .ifdef  BOARD_VIRT_LLM
        .equ    UART_CON, 0
        .equ    UART_LLM, 0x09000000
        .else
        .equ    UART_CON, 0x09000000
        .equ    UART_LLM, 0
        .endif
        .equ    UART_LLM_CLK, 24000000
        .equ    MAP_DEV_LO, 0                   // devices in the first GiB
        .equ    MAP_DEV_HI, 1
        .equ    MAP_RAM_LO, 1                   // RAM from 0x4000_0000
        .equ    MAP_RAM_HI, 256
        .endif

        .equ    MAX_CPUS, 64
        .equ    STACK_SHIFT, 14                 // 16 KiB of stack per core
