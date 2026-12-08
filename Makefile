# llm.asm-radxa3w -- see docs/PLAN.md and docs/DESIGN.md.
#
#   make            the image for BOARD=virt (default), virt-llm or radxa3w; EXACT=1 for
#                   the verification kernel
#   make run        chat with it in QEMU; ARGS='prompt="..." max_tokens=64' for bootargs
#   make test-qemu  boot it in QEMU and compare with the oracle
#   make test-serial  the LLM port's protocol, in QEMU (BOARD=virt-llm image)
#   make test       kernel vectors (native and emulated Cortex-A55), source checks,
#                   and whole-engine parity with the oracle on the real model
#   make test-a55   whole-engine parity under an emulated Cortex-A55 (slow)
#   make size       bytes per file in the image

AS      := as
ASFLAGS := -march=armv8.2-a+dotprod -I.
CLANG   := clang --target=aarch64-linux-gnu -march=armv8.2-a+dotprod -I. -c
BUILD   := build
A55     := qemu-aarch64 -cpu cortex-a55

ENGINE  := math matmul head2 tokenizer transformer
MODEL   := models/qwen3-0.6b-q8_0.asmbin
# File-private routines the test driver calls directly.
PRIVATE := expf4 expf1 sincos64 log64 exp64 g_xq g_xs g_pool g_h2l

ENGINE_O := $(ENGINE:%=$(BUILD)/engine/%.o) $(BUILD)/engine/smp.o
T        := $(BUILD)/test

all: image

$(BUILD)/engine/%.o: engine/%.s macros.inc engine/constants.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/$*.o
	@objcopy -O binary -j .text $@ $@.gas.bin && objcopy -O binary -j .text $(BUILD)/clang/$*.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

$(BUILD)/engine/smp.o: smp.s macros.inc board.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/smp.o
	@objcopy -O binary -j .text -j .text.init $@ $@.gas.bin && objcopy -O binary -j .text -j .text.init $(BUILD)/clang/smp.o $@.clang.bin \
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

KERNELS := math matmul head2
$(T)/kt: $(T)/kt.o $(KERNELS:%=$(T)/%.o)
	ld -static $^ -o $@

$(T)/kt-exact: $(T)/kt.o $(patsubst %,$(T)/%.o,$(KERNELS:matmul=matmul-exact))
	ld -static $^ -o $@

# run: the whole engine as a Linux program. run-exact: with the verification kernel.
# --gc-sections drops smp.s's bring-up code (.text.init), which needs the platform.
$(T)/run: $(T)/run.o $(ENGINE:%=$(T)/%.o) $(T)/smp.o
	ld -static --gc-sections $^ -o $@

$(T)/run-exact: $(T)/run.o $(patsubst %,$(T)/%.o,$(ENGINE:matmul=matmul-exact)) $(T)/smp.o
	ld -static --gc-sections $^ -o $@

test: $(T)/kt $(T)/kt-exact $(T)/run $(T)/run-exact
	@echo "== kernel vectors, native"
	@python3 tests/kernels.py --driver $(T)/kt --sdot
	@echo "== kernel vectors, $(A55)"
	@python3 tests/kernels.py --driver $(T)/kt --sdot --run "$(A55)"
	@echo "== matmul kernels, verification build (EXACT=1), native and $(A55)"
	@python3 tests/kernels.py --driver $(T)/kt-exact --kernel matmul_q8_0_range,quantize_x_q8_0
	@python3 tests/kernels.py --driver $(T)/kt-exact --kernel matmul_q8_0_range --run "$(A55)"
	@echo "== the output layer in two stages against the kernel's logits, native and $(A55)"
	@python3 tests/head2.py --driver $(T)/kt
	@python3 tests/head2.py --driver $(T)/kt --run "$(A55)"
	@python3 tests/head2.py --driver $(T)/kt-exact
	@sh tests/checks.sh $(BUILD)
	@echo "== parity with the oracle, verification build (EXACT=1)"
	@python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 1,4
	@echo "== parity with the oracle, shipped sdot kernel"
	@python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 1,2,3,4,8

# Whole-engine parity on the real model under an emulated Cortex-A55: about
# five minutes, so not part of `make test`.
test-a55: $(T)/run $(T)/run-exact
	python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 4 --prefix "$(A55)"
	python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 4 --prefix "$(A55)"

# --- the image -------------------------------------------------------------
# BOARD=virt (QEMU, the default) or BOARD=radxa3w. EXACT=1 links the verification
# kernel. Every platform file is also assembled with clang and compared.
BOARD    ?= virt
EXACT    ?= 0
PLATFORM := boot fdt drivers runtime smp kernel serial
I        := $(BUILD)/$(BOARD)$(if $(filter 1,$(EXACT)),-exact)
BOARDSYM := $(if $(filter radxa3w,$(BOARD)),BOARD_RADXA3W,$(if $(filter virt-llm,$(BOARD)),BOARD_VIRT_LLM,BOARD_VIRT))
IMAGE_O  := $(PLATFORM:%=$(I)/%.o) $(ENGINE:%=$(I)/%.o)

$(I)/%.o: %.s macros.inc board.inc engine/constants.inc
	@mkdir -p $(I)/clang
	$(AS) $(ASFLAGS) --defsym $(BOARDSYM)=1 $< -o $@
	@$(CLANG) -Wa,-defsym,$(BOARDSYM)=1 $< -o $(I)/clang/$*.o
	@objcopy -O binary -j .text -j .text.boot -j .text.init $@ $@.gas.bin && objcopy -O binary -j .text -j .text.boot -j .text.init $(I)/clang/$*.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

$(I)/%.o: engine/%.s macros.inc engine/constants.inc
	@mkdir -p $(I)
	$(AS) $(ASFLAGS) --defsym EXACT=$(EXACT) $< -o $@

$(I)/image.elf: $(IMAGE_O) link.ld
	ld -T link.ld --no-warn-rwx-segments $(IMAGE_O) -o $@
	@! readelf -r $@ | grep -q R_AARCH64 || { echo "image has relocations"; exit 1; }

$(I)/image.img: $(I)/image.elf
	objcopy -O binary $< $@

image: $(I)/image.img
	@wc -c $<

# Boot the image in QEMU and compare with the oracle: KVM at 1, 4 and 7 cores,
# with a scripted console session. test-qemu-a55 adds an emulated Cortex-A55
# entered at EL1 and at EL2 (about 20 minutes).
test-qemu: $(I)/image.img
	python3 tests/qemu.py --image $< --model $(MODEL)

test-qemu-a55: $(I)/image.img
	python3 tests/qemu.py --image $< --model $(MODEL) --config a55-el2-4,a55-el1-4,a55-el2-1,a55-el1-1

# The LLM port's protocol, on the image whose one UART is that port (about
# four minutes under KVM). test-serial-a55: a shorter pass on an emulated
# Cortex-A55.
test-serial:
	@$(MAKE) --no-print-directory BOARD=virt-llm image
	python3 tests/protocol.py --image $(BUILD)/virt-llm/image.img --model $(MODEL)

test-serial-a55:
	@$(MAKE) --no-print-directory BOARD=virt-llm image
	python3 tests/protocol.py --image $(BUILD)/virt-llm/image.img --model $(MODEL) --a55

# Bytes per file in the image (.text and .rodata), and the image itself.
size: $(I)/image.img
	@size $(IMAGE_O) | awk 'NR>1 {printf "%6d  %s\n", $$1, $$6}'
	@wc -c $< | awk '{printf "%6d  image (budget 40000)\n", $$1}'

# Chat with the image in QEMU (KVM, 4 cores). Ctrl-A X leaves QEMU.
run: $(I)/image.img
	qemu-system-aarch64 -M virt -accel kvm -cpu host -smp 4 -m 2G -nographic \
	  -kernel $< -initrd $(MODEL) -append "$(ARGS)"

clean:
	rm -rf $(BUILD)/engine $(BUILD)/clang $(BUILD)/test $(BUILD)/virt* $(BUILD)/radxa3w*

.DELETE_ON_ERROR:
.PHONY: all test test-a55 test-qemu test-qemu-a55 test-serial test-serial-a55 size run clean image
