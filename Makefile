# llm.asm-pi -- see docs/PLAN.md and docs/DESIGN.md.
#
#   make            build what exists so far (M2: the engine objects)
#   make test       kernel vectors (native and emulated Cortex-A76), source checks,
#                   and whole-engine parity with the oracle on the real model
#   make test-a76   whole-engine parity under an emulated Cortex-A76 (slow)
#   make size       bytes per engine file
#   make run        boot the M0 hello image in QEMU

AS      := as
ASFLAGS := -march=armv8.2-a+dotprod -I.
CLANG   := clang --target=aarch64-linux-gnu -march=armv8.2-a+dotprod -I. -c
BUILD   := build
A76     := qemu-aarch64 -cpu cortex-a76
QEMU    := qemu-system-aarch64 -M virt -cpu cortex-a76 -m 256 -nographic

ENGINE  := math matmul tokenizer transformer
MODEL   := models/qwen3-0.6b-q8_0.asmbin
# File-private routines the test driver calls directly.
PRIVATE := expf4 expf1 sincos64 log64 exp64 g_xq g_xs g_pool

ENGINE_O := $(ENGINE:%=$(BUILD)/engine/%.o) $(BUILD)/engine/smp.o
T        := $(BUILD)/test

all: $(ENGINE_O)

$(BUILD)/engine/%.o: engine/%.s macros.inc engine/constants.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/$*.o
	@objcopy -O binary -j .text $@ $@.gas.bin && objcopy -O binary -j .text $(BUILD)/clang/$*.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

$(BUILD)/engine/smp.o: smp.s macros.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/smp.o
	@objcopy -O binary -j .text $@ $@.gas.bin && objcopy -O binary -j .text $(BUILD)/clang/smp.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

# The verification kernel: matmul.s with EXACT=1 (docs/DESIGN.md, section 7).
$(BUILD)/engine/matmul-exact.o: engine/matmul.s macros.inc
	@mkdir -p $(@D)
	$(AS) $(ASFLAGS) --defsym EXACT=1 $< -o $@

# kt: the shipped engine. kt-exact: the same with the verification kernel.
$(T)/%.o: $(BUILD)/engine/%.o
	@mkdir -p $(T)
	objcopy $(PRIVATE:%=--globalize-symbol=%) $< $@

$(T)/kt.o: tests/kt.s macros.inc
	@mkdir -p $(T)
	$(AS) $(ASFLAGS) $< -o $@

$(T)/run.o: tests/run.s macros.inc engine/constants.inc
	@mkdir -p $(T)
	$(AS) $(ASFLAGS) $< -o $@

KERNELS := math matmul
$(T)/kt: $(T)/kt.o $(KERNELS:%=$(T)/%.o)
	ld -static $^ -o $@

$(T)/kt-exact: $(T)/kt.o $(patsubst %,$(T)/%.o,$(KERNELS:matmul=matmul-exact))
	ld -static $^ -o $@

# run: the whole engine as a Linux program. run-exact: with the verification kernel.
$(T)/run: $(T)/run.o $(ENGINE:%=$(T)/%.o) $(T)/smp.o
	ld -static $^ -o $@

$(T)/run-exact: $(T)/run.o $(patsubst %,$(T)/%.o,$(ENGINE:matmul=matmul-exact)) $(T)/smp.o
	ld -static $^ -o $@

test: $(T)/kt $(T)/kt-exact $(T)/run $(T)/run-exact
	@echo "== kernel vectors, native"
	@python3 tests/kernels.py --driver $(T)/kt --sdot
	@echo "== kernel vectors, $(A76)"
	@python3 tests/kernels.py --driver $(T)/kt --sdot --run "$(A76)"
	@echo "== matmul kernels, verification build (EXACT=1), native and $(A76)"
	@python3 tests/kernels.py --driver $(T)/kt-exact --kernel matmul_q8_0_range,quantize_x_q8_0
	@python3 tests/kernels.py --driver $(T)/kt-exact --kernel matmul_q8_0_range --run "$(A76)"
	@sh tests/checks.sh $(BUILD)
	@echo "== parity with the oracle, verification build (EXACT=1)"
	@python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 1,4
	@echo "== parity with the oracle, shipped sdot kernel"
	@python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 1,2,3,4,8

# Whole-engine parity on the real model under an emulated Cortex-A76: about
# five minutes, so not part of `make test`.
test-a76: $(T)/run $(T)/run-exact
	python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 4 --prefix "$(A76)"
	python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 4 --prefix "$(A76)"

size: $(ENGINE_O)
	@size $(ENGINE_O) | awk 'NR>1 {printf "%6d  %s\n", $$1, $$6; t += $$1} END {printf "%6d  total (text + rodata)\n", t}'

$(BUILD)/hello.img: tests/hello.s
	@mkdir -p $(BUILD)
	$(AS) $(ASFLAGS) $< -o $(BUILD)/hello.o
	ld -Ttext=0 -e _start $(BUILD)/hello.o -o $(BUILD)/hello.elf
	objcopy -O binary $(BUILD)/hello.elf $@

run: $(BUILD)/hello.img
	$(QEMU) -kernel $<

clean:
	rm -rf $(BUILD)/engine $(BUILD)/clang $(BUILD)/test $(BUILD)/hello*

.PHONY: all test test-a76 size run clean
