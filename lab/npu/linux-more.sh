#!/bin/sh
# linux-more.sh -- on the card's Debian, in /llm/npu beside bench and trace.so (built by
# the first run): more of Rockchip's register lists, for batches above two and the
# model's shapes, then timings. Output to the serial console.
cd /llm/npu || exit 1
echo "NPU-MORE-START $(date)"
for f in freq volt; do echo "rknpu/$f: $(cat /sys/kernel/debug/rknpu/$f 2>&1)"; done
grep -E 'dmc|ddr' /sys/kernel/debug/clk/clk_summary | head -5
echo "== traces"
for s in "3 64 32" "4 64 32" "5 64 32" "8 64 32" "9 64 32" "16 64 32" "17 64 32" "32 64 32" "64 64 32" \
         "1 32 32" "2 32 32" "16 32 4096" \
         "1 1024 4096" "2 1024 4096" "4 1024 4096" "16 1024 4096" "32 1024 4096" "64 1024 4096" "16 1024 6144" \
         "2 2048 1024" "16 2048 1024" "32 2048 1024" "2 3072 1024" "6 3072 1024" "16 3072 1024" "32 3072 1024"; do
    echo "TRACE-RUN $s 1 1"
    LD_PRELOAD=./trace.so timeout 120 ./bench $s 1 1 2>&1 | grep -E 'TRACE|BENCH|sizes|rror|fail'
done
echo "== timing"
echo performance > /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null
for s in "2 1024 4096" "16 1024 4096" "32 1024 4096" "64 1024 4096" "16 1024 6144" "32 1024 6144" \
         "16 2048 1024" "32 2048 1024" "16 3072 1024" "32 3072 1024" "16 32 4096"; do
    timeout 120 ./bench $s 30 1 2>&1 | grep -E 'BENCH|rror|fail'
done
for f in freq volt; do echo "rknpu/$f: $(cat /sys/kernel/debug/rknpu/$f 2>&1)"; done
grep -E 'dmc|ddr' /sys/kernel/debug/clk/clk_summary | head -5
echo "NPU-MORE-DONE"
