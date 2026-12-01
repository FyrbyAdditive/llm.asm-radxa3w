// ============================================================================
// serial.s -- the LLM port: frames in and out, and the requests they carry.
// The bytes are fixed in docs/DESIGN.md, section 9.
//
//   void serial_init(u64 threads, u64 ctx)   send READY, and keep it for PING
//   void serial_idle(void)     poll the port while nothing is generating; a
//                              GENERATE runs to its DONE before this returns
//   u64  serial_busy(void)     poll it while the console is generating: any
//                              request is answered BUSY; always returns 0
//
// A frame on the wire is COBS(type | body | crc32) and a zero byte. Bytes are
// collected in g_rx until the zero, decoded in place, and checked; a frame
// that fails is answered with ERROR and forgotten, so the receiver is in step
// again after any zero. One call takes at most one frame from the UART.
//
// Origin: ours; there is no reference. COBS after Cheshire and Baker,
// "Consistent Overhead Byte Stuffing" (1999); CRC-32 by the A64 crc32b
// instruction.
// ============================================================================

        .arch   armv8.2-a+dotprod+crc
        .include "macros.inc"

        .equ    BODY_MAX, 2043
        .equ    FRAME_MAX, BODY_MAX + 5         // decoded: type, body, crc
        .equ    WIRE_MAX, 2058                  // encoded, without the zero
        .equ    RX_LEN, 2064                    // g_rx: bytes collected so far
        .equ    RX_READY, 2072                  // READY's body
        .equ    RX_SEED, 2080                   // the sampler state of a request

        .equ    T_GENERATE, 0x01
        .equ    T_CANCEL, 0x02
        .equ    T_PING, 0x03
        .equ    T_READY, 0x81
        .equ    T_TOKEN, 0x82
        .equ    T_DONE, 0x83
        .equ    T_ERROR, 0x84
        .equ    E_BAD_FRAME, 1
        .equ    E_BAD_TYPE, 2
        .equ    E_BAD_BODY, 3
        .equ    E_BUSY, 4
        .equ    E_CONTEXT_FULL, 5

        .text

// void serial_init(u64 threads, u64 ctx)
fn serial_init
        adrl    x9, g_rx
        mov     w10, #1                         // protocol version
        strb    w10, [x9, #RX_READY]
        strb    w0, [x9, #RX_READY + 1]
        strh    w1, [x9, #RX_READY + 2]
        // falls through
// ready: send READY.
ready:  adrl    x1, g_rx+RX_READY
        mov     x2, #4
        mov     w0, #T_READY
        b       send

// void serial_idle(void)
fn serial_idle
        stp     x29, x30, [sp, #-48]!           // and the request's record
        bl      frame
        tbnz    x0, #63, 9f
        cmp     w0, #T_CANCEL                   // nothing to cancel
        b.eq    9f
        cmp     w0, #T_GENERATE
        b.eq    1f
        cmp     w0, #T_PING
        mov     w0, #E_BAD_TYPE
        b.ne    8f
        mov     w0, #E_BAD_BODY
        cbnz    x2, 8f
        bl      ready
        b       9f

1:      mov     w0, #E_BAD_BODY                 // GENERATE: 16 bytes, then text
        cmp     x2, #17
        b.lo    8f
        ldrh    w3, [x1]                        // flags and the reserved byte
        cmp     w3, #3
        b.hi    8f
        orr     x3, x3, #4                      // from this port
        add     x0, x1, #16
        ldr     s0, [x1, #4]
        ldr     s1, [x1, #8]
        ldr     w9, [x1, #12]
        adrl    x4, g_rx+RX_SEED
        str     x9, [x4]
        ldrh    w9, [x1, #2]
        sub     x1, x2, #16
        mov     x2, x9
        adr     x5, token
        adr     x6, cancel
        add     x7, sp, #16
        bl      generate
        tbnz    x0, #63, 2f
        add     x1, sp, #16                     // its record is DONE's body
        mov     x2, #24
        mov     w0, #T_DONE
        bl      send
        b       9f
2:      mov     w0, #E_CONTEXT_FULL
8:      bl      error
9:      ldp     x29, x30, [sp], #48
        ret

// token: the generation's output routine: the bytes x0, length x1, as TOKEN.
token:  cbz     x1, 1f
        mov     x2, x1
        mov     x1, x0
        mov     w0, #T_TOKEN
        b       send
1:      ret

// u64 serial_busy(void), and cancel: the generation's poll routine, which is
// the same but answers 1 to CANCEL.
fn serial_busy
        mov     x9, #0
        b       1f
cancel: mov     x9, #1
1:      push2   x29, x30
        push2   x19, x20
        mov     x19, x9
        bl      frame
        tbnz    x0, #63, 2f
        cmp     w0, #T_CANCEL
        b.eq    3f
        mov     w0, #E_BUSY
        bl      error
2:      mov     x19, #0
3:      mov     x0, x19
        pop2    x19, x20
        pop2    x29, x30
        ret

// ----------------------------------------------------------------------------
// frame: take what the UART has, up to the end of one frame.
// x0 = the frame's type, x1 = its body, x2 = the body's length; or x0 = -1
// when no frame is complete yet, or the one that was has been refused.
// x19 g_rx, x20 bytes collected.
// ----------------------------------------------------------------------------
frame:  push2   x29, x30
        push2   x19, x20
        adrl    x19, g_rx
        ldr     x20, [x19, #RX_LEN]
1:      bl      llm_getc
        tbnz    x0, #63, 9f
        cbz     x0, 2f
        cmp     x20, #WIRE_MAX                  // too long: count it, keep none
        b.hs    11f
        strb    w0, [x19, x20]
11:     add     x20, x20, #1
        b       1b
2:      mov     x2, x20                         // a zero: the frame is x2 bytes
        mov     x20, #0
        cbz     x2, 1b                          // none: a zero to flush the line
        cmp     x2, #WIRE_MAX
        b.hi    8f
        mov     x3, #0                          // COBS, in place: x3 read, x4 write
        mov     x4, #0
3:      ldrb    w5, [x19, x3]                   // a code: one more than the bytes after it
        add     x3, x3, #1
        sub     w6, w5, #1
        add     x7, x3, x6
        cmp     x7, x2
        b.hi    8f
4:      cbz     w6, 5f
        ldrb    w9, [x19, x3]
        add     x3, x3, #1
        strb    w9, [x19, x4]
        add     x4, x4, #1
        sub     w6, w6, #1
        b       4b
5:      cmp     x3, x2
        b.hs    6f
        cmp     w5, #0xff                       // a full run stands for no zero
        b.eq    3b
        strb    wzr, [x19, x4]
        add     x4, x4, #1
        b       3b
6:      subs    x2, x4, #5                      // x2 = the body's length
        b.lo    8f
        cmp     x2, #BODY_MAX
        b.hi    8f
        mov     x0, x19
        add     x1, x2, #1
        bl      crc
        add     x9, x19, x2
        ldur    w9, [x9, #1]
        cmp     w0, w9
        b.ne    8f
        ldrb    w0, [x19]
        add     x1, x19, #1
        b       10f
8:      mov     w0, #E_BAD_FRAME
        bl      error
9:      mov     x0, #-1
10:     str     x20, [x19, #RX_LEN]
        pop2    x19, x20
        pop2    x29, x30
        ret

// crc: w0 = CRC-32 of the x1 bytes at x0. Uses x9, x10; keeps x2.
crc:    mov     w9, #-1
1:      cbz     x1, 2f
        ldrb    w10, [x0], #1
        crc32b  w9, w9, w10
        sub     x1, x1, #1
        b       1b
2:      mvn     w0, w9
        ret

// error: send ERROR with the code w0.
error:  adrl    x1, g_tx+FRAME_MAX            // a byte the frame does not reach
        strb    w0, [x1]
        mov     x2, #1
        mov     w0, #T_ERROR
        // falls through
// ----------------------------------------------------------------------------
// send: one frame of type w0 with the x2 bytes at x1 as its body (cut at
// BODY_MAX). The frame is put together in g_tx, then encoded as it is sent.
// x19 g_tx, x20 its length, x21 next byte to send, x22 end of the run,
// x23 the run's length.
// ----------------------------------------------------------------------------
send:   stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        str     x23, [sp, #48]
        adrl    x19, g_tx
        strb    w0, [x19]
        mov     x20, #1
        cmp     x2, #BODY_MAX
        mov     x9, #BODY_MAX
        csel    x2, x2, x9, ls
1:      cbz     x2, 2f
        ldrb    w9, [x1], #1
        strb    w9, [x19, x20]
        add     x20, x20, #1
        sub     x2, x2, #1
        b       1b
2:      mov     x0, x19
        mov     x1, x20
        bl      crc
        str     w0, [x19, x20]
        add     x20, x20, #4
        mov     x21, #0
3:      mov     x22, x21                        // a run ends at a zero, at 254
4:      cmp     x22, x20                        // bytes, or with the frame
        b.hs    5f
        ldrb    w9, [x19, x22]
        cbz     w9, 5f
        add     x22, x22, #1
        sub     x9, x22, x21
        cmp     x9, #254
        b.lo    4b
5:      sub     x23, x22, x21
        add     w0, w23, #1                     // its code, then its bytes
        bl      llm_putc
6:      cmp     x21, x22
        b.hs    7f
        ldrb    w0, [x19, x21]
        add     x21, x21, #1
        bl      llm_putc
        b       6b
7:      cmp     x21, x20
        b.hs    8f
        cmp     x23, #254                       // a full run takes no zero with it
        b.eq    3b
        add     x21, x21, #1                    // step over the zero; if it was
        b       3b                              // the last byte, an empty run follows
8:      mov     w0, #0
        bl      llm_putc
        ldr     x23, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

        .bss
        .balign 8
g_rx:   .space  RX_LEN                          // a frame as received, then decoded
        .space  8                               // RX_LEN
        .space  8                               // RX_READY
        .space  8                               // RX_SEED
g_tx:   .space  FRAME_MAX + 8                   // a frame to send, and error's byte
