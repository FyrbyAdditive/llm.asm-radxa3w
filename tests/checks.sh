#!/bin/sh
# Source and object checks that the plan's M2 acceptance names.
# usage: checks.sh BUILD_DIR
set -e
B=$1
echo "== source checks"
fail=0
# No syscall in the engine or the pool.
if grep -nE '^\s*svc\b' engine/*.s smp.s; then echo "  FAIL  svc in engine/ or smp.s"; fail=1; else echo "  ok    no svc in engine/ or smp.s"; fi
# x18 is never used.
if grep -nE "\b[xw]18\b" engine/*.s *.s macros.inc board.inc; then echo "  FAIL  x18 used"; fail=1; else echo "  ok    x18 unused"; fi
# Nothing from the dropped list (docs/DESIGN.md, section 7).
if grep -niE 'smmla|i8mm|numa|pretok|q4_|gguf|deltanet|conv4|\.asmbin v3|fp32 scale' engine/*.s smp.s | grep -viE '^[^:]+:[0-9]+:\s*//'; then
    echo "  FAIL  dropped feature present"; fail=1
else echo "  ok    nothing from the dropped list"; fi
# No absolute addresses: the image is linked at 0 and runs anywhere.
for o in $B/engine/*.o; do
    case $o in *.bin) continue;; esac
    if readelf -r $o | grep -E 'R_AARCH64_ABS(64|32)'; then echo "  FAIL  absolute relocation in $o"; fail=1; fi
done
[ $fail = 0 ] && echo "  ok    no absolute relocations"
exit $fail
