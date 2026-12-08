#!/bin/bash
# soak_f.sh CYCLES: the final lab tree npu/r4 in both configurations, every row-scaled (RQ_MIN_N=1, expectations
# npu/fin1) and prompt batches only (RQ_MIN_N=2, npu/fin2). Each: build, upload, then per cycle 100 benches, the long
# reply and the five prompts, every reply compared with the host build's tokens for the same arithmetic.
S=/tmp/claude-1000/s/352080694220/scratchpad
cd $S || exit 1; CY=$1
for cfg in "1 0xdc896786 0x474ca26e" "2 0x816384da 0x78b40a04"; do
  set -- $cfg; N=$1; BC=$2; LC=$3; P=f$N
  echo "== RQ_MIN_N=$N build and upload $(date +%T)"
  DEFS="RQ_MIN_N=$N" npu/board.sh r4 ${P}u 1 > soakf-$N-up.out 2>&1; cat soakf-$N-up.out
  grep -q "$BC" soakf-$N-up.out || { echo "STOP: upload or first bench failed"; exit 1; }
  for c in $(seq 1 $CY); do
    echo "== RQ_MIN_N=$N cycle $c $(date +%T)"
    python3 expr.py ${P}b$c nlab 0x7fff2076 1 1 "print_tokens=1" 100 > soakf-$N-$c-bench.out 2>&1
    sed 's/ctx=.*//' soakf-$N-$c-bench.out | awk '/prefill/{p[$8]++} /decode/{d[$8]++} /model crc|reboot|trap|RESP/{print} END{for(k in p)print "prefill",k,p[k]; for(k in d)print "decode",k,d[k]}' | sort
    grep -q 'rebooted to U-Boot' soakf-$N-$c-bench.out && grep -q 'model crc 2e1495b4' soakf-$N-$c-bench.out || { echo "STOP: bench run failed"; exit 1; }
    n=$(grep -o "$BC" soakf-$N-$c-bench.out | wc -l); echo "replies the host's: $n"
    [ "$n" = 100 ] || { echo "STOP: a reply differed"; exit 1; }
    python3 long_r.py ${P}l$c nlab 2000 > soakf-$N-$c-long.out 2>&1
    tail -4 soakf-$N-$c-long.out | cut -c1-120
    grep -q "$LC" soakf-$N-$c-long.out && grep -q 'rebooted' soakf-$N-$c-long.out || { echo "STOP: long reply failed"; exit 1; }
    python3 parity_r.py ${P}p$c nlab 0x7fff2076 fin$N > soakf-$N-$c-parity.out 2>&1
    cat soakf-$N-$c-parity.out
    grep -q 'ALL MATCH | rebooted' soakf-$N-$c-parity.out || { echo "STOP: parity failed"; exit 1; }
  done
done
echo "== all cycles passed $(date +%T)"
