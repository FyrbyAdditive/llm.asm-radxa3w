#!/bin/bash
# board.sh TREE TAG NBENCH: build TREE's board image with DEFS (default "RQ_MIN_N=2"), upload it to 0x1f00000
# (only the words that differ from what is there), bench it NBENCH times at each of THREADS (default 4) with BARGS.
S=/tmp/claude-1000/s/352080694220/scratchpad
L=/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-rowq.log
cd $S/npu/$1 || exit 1
A="-march=armv8.2-a+dotprod -I."; C="clang --target=aarch64-linux-gnu -march=armv8.2-a+dotprod -I. -c"
for d in ${DEFS:-RQ_MIN_N=2}; do A="$A --defsym $d"; C="$C -Wa,-defsym,$d"; done
make -B BOARD=radxa3w BUILD=build-b ASFLAGS="$A" CLANG="$C" image 2>&1 | grep -i 'error\|disagree' && exit 1
[ "$(xxd -s 0x7d0 -l 4 -p build-b/radxa3w/image.img)" = 7620ff7f ] || { echo "clock word moved"; exit 1; }
cd $S && python3 npu/mkup.py npu/$1/build-b/radxa3w/image.img 1f00000 $S/npu/$2.up $S/npu/stash.img || exit 1
want=$(python3 -c "import zlib,sys;d=open('npu/$1/build-b/radxa3w/image.img','rb').read();d+=b'\0'*(-len(d)%8);print('%08x'%zlib.crc32(d))")
{ echo "echo UP $2"; cat npu/$2.up; echo "echo UPDONE $2"; } >> cmd
t=0; until tr -d '\r\000' < $L | grep -aq "^UPDONE $2\$"; do sleep 3; t=$((t+3)); [ $t -ge 500 ] && { echo "upload did not finish"; exit 1; }; done
got=$(tr -d '\r\000' < $L | awk "/^UP $2\$/{f=1} f" | grep -a 'crc32 for' | tail -1 | awk '{print $NF}')
[ "$got" = "$want" ] || { echo "upload checksum $got, want $want"; rm -f npu/stash.img; exit 1; }
cp npu/$1/build-b/radxa3w/image.img npu/stash.img
for th in ${THREADS:-4}; do python3 expr.py $2t$th nlab 0x7fff2076 1 1 "print_tokens=1 threads=$th ${BARGS}" $3 2>&1 | grep -v 'model crc\|rebooted\|cores :' | cut -c1-200; done
