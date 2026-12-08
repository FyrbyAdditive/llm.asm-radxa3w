#!/bin/bash
cd /tmp/claude-1000/s/352080694220/scratchpad/npu
i=0
for a in 0xf80 0x1000 0x1100 0x1240 0xe00; do
  echo "== RQ_AT=$a RQ_AT1=0x1fc0"
  DEFS="RQ_MIN_N=1 RQ_AT=$a RQ_AT1=0x1fc0" ./board.sh r6p pb$i 1 2>&1 | tail -5
  i=$((i+1))
done
