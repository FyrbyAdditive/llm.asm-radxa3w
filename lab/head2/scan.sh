#!/bin/bash
# scan.sh: prefill and decode ticks of the counter build for each place of the digits in a cache way.
cd /tmp/claude-1000/s/352080694220/scratchpad/npu
for k in 1 2 3 4 5 6 7; do
  a=$((k * 1024 + 0x380)); a1=$((k * 1024 + 0x3c0))
  echo "== RQ_AT=$a RQ_AT1=$a1"
  DEFS="RQ_MIN_N=1 RQ_AT=$a RQ_AT1=$a1" ./board.sh r6p pa$k 1 2>&1 | tail -5
done
