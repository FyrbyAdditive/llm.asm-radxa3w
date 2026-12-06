// board.inc -- what differs between the two targets and is not in the device
// tree. Assemble with --defsym BOARD_RADXA3W=1 for the Radxa ZERO 3W (Rockchip
// RK3566); the default is QEMU's virt machine, the test double. QEMU 8.2.2
// gives virt one UART, so BOARD_VIRT_LLM=1 builds the same image with that
// UART as the LLM port and no console (docs/DESIGN.md, D8). A UART at 0 is
// absent.
//
// UART_PL011: 1 if the UARTs are PL011s (virt), 0 if they are 16550s with
// registers 4 bytes apart (the RK3566's).
//
// MAP_*: the translation table has one entry per GiB. Entries RAM_LO up to
// RAM_HI are normal memory, except DEV_LO up to DEV_HI, which are device
// memory; the rest is unmapped. No RAM in the device entries is used.

        .ifdef  BOARD_RADXA3W
        .equ    UART_PL011, 0
        .equ    UART_CON, 0xfe660000            // UART2: header pins 8 (TX), 10 (RX); 1,500,000 baud from U-Boot
        .equ    UART_LLM, 0xfe680000            // UART4: header pins 18 (TX), 16 (RX) (to bring up in M5)
        .equ    UART_LLM_CLK, 24000000          // its clock in Hz (to confirm in M5)
        .equ    MAP_RAM_LO, 0                   // RAM from 0, up to 8 GiB of it
        .equ    MAP_RAM_HI, 16
        .equ    MAP_DEV_LO, 3                   // peripherals at 0xfc00_0000 and up
        .equ    MAP_DEV_HI, 4
        .else
        .equ    UART_PL011, 1
        .ifdef  BOARD_VIRT_LLM
        .equ    UART_CON, 0
        .equ    UART_LLM, 0x09000000
        .else
        .equ    UART_CON, 0x09000000
        .equ    UART_LLM, 0
        .endif
        .equ    UART_LLM_CLK, 24000000
        .equ    MAP_RAM_LO, 0                   // RAM from 0x4000_0000
        .equ    MAP_RAM_HI, 256
        .equ    MAP_DEV_LO, 0                   // devices in the first GiB
        .equ    MAP_DEV_HI, 1
        .endif

        .equ    MAX_CPUS, 64
        .equ    STACK_SHIFT, 14                 // 16 KiB of stack per core
