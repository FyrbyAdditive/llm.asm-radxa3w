#!/bin/bash
# Restart the per-character logger with an empty queue.
S=/tmp/claude-1000/s/352080694220/scratchpad
cd /home/tim/VSCode/llm.asm-radxa3w || exit 1
pkill -f '^python3 .*console_old.py /dev/serial'; sleep 1
(setsid nohup python3 $S/console_old.py /dev/serial/by-id/usb-FTDI_FT232R_USB_UART_BG00S060-if00-port0 tests/logs/2026-12-08-rowq.log $S/cmd stop > $S/console.err 2>&1 &)
sleep 2; pgrep -f '^python3 .*console_old.py /dev/serial' > $S/logger.pid; cat $S/logger.pid
