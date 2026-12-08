#!/bin/bash
# soak_g.sh CYCLES: lab tree npu/r6 (two-stage output layer) with shipped arithmetic in the layers (RQ_MIN_N=99,
# reference tokens) and with row-scaled prompt batches (RQ_MIN_N=2, expectations npu/fin2) or every batch (RQ_MIN_N=1, npu/fin3). Each: build, upload, then
# per cycle 100 benches, the long reply and the five prompts, every reply compared with the expected tokens.
S=/tmp/claude-1000/s/352080694220/scratchpad
cd $S || exit 1; CY=$1
for cfg in "99 0xc3cb7bce 0x657c6a40 ref192" "2 0x816384da 0x78b40a04 fin2" "1 0x9cb0161b 0xd10954f9 fin3"; do
  set -- $cfg; N=$1; BC=$2; LC=$3; W=$4; P=v$N
  echo "== RQ_MIN_N=$N build and upload $(date +%T)"
  DEFS="RQ_MIN_N=$N" npu/board.sh r6 ${P}u 1 > soakg-$N-up.out 2>&1; cat soakg-$N-up.out
  grep -q "$BC" soakg-$N-up.out || { echo "STOP: upload or first bench failed"; exit 1; }
  for c in $(seq 1 $CY); do
    echo "== RQ_MIN_N=$N cycle $c $(date +%T)"
    python3 expr.py ${P}b$c nlab 0x7fff2076 1 1 "print_tokens=1" 100 > soakg-$N-$c-bench.out 2>&1
    sed 's/ctx=.*//' soakg-$N-$c-bench.out | awk '/prefill/{p[$8]++} /decode/{d[$8]++} /model crc|reboot|trap|RESP/{print} END{for(k in p)print "prefill",k,p[k]; for(k in d)print "decode",k,d[k]}' | sort
    grep -q 'rebooted to U-Boot' soakg-$N-$c-bench.out && grep -q 'model crc 2e1495b4' soakg-$N-$c-bench.out || { echo "STOP: bench run failed"; exit 1; }
    n=$(grep -o "$BC" soakg-$N-$c-bench.out | wc -l); echo "replies the host's: $n"
    [ "$n" = 100 ] || { echo "STOP: a reply differed"; exit 1; }
    python3 long_r.py ${P}l$c nlab 2000 > soakg-$N-$c-long.out 2>&1
    tail -4 soakg-$N-$c-long.out | cut -c1-120
    grep -q "$LC" soakg-$N-$c-long.out && grep -q 'rebooted' soakg-$N-$c-long.out || { echo "STOP: long reply failed"; exit 1; }
    python3 parity_r.py ${P}p$c nlab 0x7fff2076 $W > soakg-$N-$c-parity.out 2>&1
    cat soakg-$N-$c-parity.out
    grep -q 'ALL MATCH | rebooted' soakg-$N-$c-parity.out || { echo "STOP: parity failed"; exit 1; }
  done
done
echo "== all cycles passed $(date +%T)"
