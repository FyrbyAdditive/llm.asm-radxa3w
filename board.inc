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
// NPU_*: the RK3566's NPU reads and writes memory itself, below 4 GiB, so it
// has a range of its own at fixed addresses, kept out of the arena.
//
// GICD, GICR, IRQ_LLM: the interrupt controller (GICv3), the boot core's part
// of it, and the LLM port's interrupt there (drivers.s).
//
// MAP_*: the translation table has one entry per GiB. Entries RAM_LO up to
// RAM_HI are normal memory, except DEV_LO up to DEV_HI, which are device
// memory; the rest is unmapped. No RAM in the device entries is used.

        .ifdef  BOARD_RADXA3W
        .equ    UART_PL011, 0
        .equ    UART_CON, 0xfe660000            // UART2: header pins 8 (TX), 10 (RX); 1,500,000 baud from U-Boot
        .equ    UART_LLM, 0xfe680000            // UART4: header pins 18 (TX), 16 (RX); drivers.s sets the pins up
        .equ    UART_LLM_CLK, 24000000          // its clock in Hz: the crystal, as drivers.s selects
        .equ    GICD, 0xfd400000
        .equ    GICR, 0xfd460000
        .equ    IRQ_LLM, 32 + 120               // UART4
        .equ    MAP_RAM_LO, 0                   // RAM from 0, up to 8 GiB of it
        .equ    MAP_RAM_HI, 16
        .equ    MAP_DEV_LO, 3                   // peripherals at 0xfc00_0000 and up
        .equ    MAP_DEV_HI, 4
        .equ    NPU, 0xfde40000                 // the NPU, and what powers and resets it
        .equ    PMU, 0xfdd90000
        .equ    CRU, 0xfdd20000
        .equ    NPU_MEM, 0x3f000000             // memory kept for the NPU, below 4 GiB (npu.s):
        .equ    NPU_MEM_SIZE, 0x21000000
        .equ    NPU_LIST, NPU_MEM               // its task's register list,
        .equ    NPU_A, 0x3f100000               // 2 BATCH vectors of up to 4096,
        .equ    NPU_C, 0x3f200000               // 2 BATCH lines of up to 8192 sums,
        .equ    NPU_T, 0x3f400000               // NPU_CHECK: its results apart,
        .equ    NPU_W, 0x40000000               // and the weights in its layout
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
        .equ    GICD, 0x08000000                // with -M virt,gic-version=3
        .equ    GICR, 0x080a0000
        .equ    IRQ_LLM, 32 + 1
        .equ    MAP_RAM_LO, 0                   // RAM from 0x4000_0000
        .equ    MAP_RAM_HI, 256
        .equ    MAP_DEV_LO, 0                   // devices in the first GiB
        .equ    MAP_DEV_HI, 1
        .endif

        .equ    MAX_CPUS, 64
        .equ    STACK_SHIFT, 14                 // 16 KiB of stack per core
