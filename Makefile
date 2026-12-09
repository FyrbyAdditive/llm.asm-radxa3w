# llm.asm-radxa3w -- see docs/PLAN.md and docs/DESIGN.md.
#
#   make            the image for BOARD=virt (default), virt-llm or radxa3w; EXACT=1 for
#                   the verification kernel
#   make run        chat with it in QEMU; ARGS='prompt="..." max_tokens=64' for bootargs
#   make test-qemu  boot it in QEMU and compare with the oracle
#   make test-serial  the LLM port's protocol, in QEMU (BOARD=virt-llm image)
#   make test       kernel vectors (native and emulated Cortex-A55), source checks,
#                   whole-engine parity of the verification builds with the oracle
#                   on the real model, and the shipped engine's replies against
#                   their recordings
#   make test-a55   the whole-engine comparisons under an emulated Cortex-A55 (slow)
#   make refs       record the shipped engine's replies again (tests/expected/rowq)
#   make size       bytes per file in the image
#   make model      fetch Qwen3-0.6B and export it with upstream's exporter
#   make parts      fetch the board's boot loader and device tree (Radxa's)
#   make card       the SD card as a file, from the image, the model and the parts

# CROSS: a prefix for the binutils. On a machine that is not arm64 it is
# aarch64-linux-gnu- unless given. The tests need arm64.
ifeq ($(origin CROSS),undefined)
CROSS   := $(if $(filter aarch64 arm64,$(shell uname -m)),,aarch64-linux-gnu-)
endif
AS      := $(CROSS)as
LD      := $(CROSS)ld
OBJCOPY := $(CROSS)objcopy
ASFLAGS := -march=armv8.2-a+dotprod -I.
CLANG   := clang --target=aarch64-linux-gnu -march=armv8.2-a+dotprod -I. -c
BUILD   := build
A55     := qemu-aarch64 -cpu cortex-a55

ENGINE  := math matmul rowq head2 tokenizer transformer
MODEL   := models/qwen3-0.6b-q8_0.asmbin
# File-private routines the test driver calls directly.
PRIVATE := expf4 expf1 sincos64 log64 exp64 g_xq g_xs g_pool g_rqx g_rqx1 g_rqs g_rqp g_h2l

ENGINE_O := $(ENGINE:%=$(BUILD)/engine/%.o) $(BUILD)/engine/smp.o
T        := $(BUILD)/test

all: image

$(BUILD)/engine/%.o: engine/%.s macros.inc engine/constants.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/$*.o
	@$(OBJCOPY) -O binary -j .text $@ $@.gas.bin && $(OBJCOPY) -O binary -j .text $(BUILD)/clang/$*.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

$(BUILD)/engine/smp.o: smp.s macros.inc board.inc
	@mkdir -p $(@D) $(BUILD)/clang
	$(AS) $(ASFLAGS) $< -o $@
	@$(CLANG) $< -o $(BUILD)/clang/smp.o
	@$(OBJCOPY) -O binary -j .text -j .text.init $@ $@.gas.bin && $(OBJCOPY) -O binary -j .text -j .text.init $(BUILD)/clang/smp.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

# The verification kernel: matmul.s with EXACT=1 (docs/DESIGN.md, section 7).
$(BUILD)/engine/matmul-exact.o: engine/matmul.s macros.inc
	@mkdir -p $(@D)
	$(AS) $(ASFLAGS) --defsym EXACT=1 $< -o $@

# The verification engine: upstream's arithmetic in every matmul of the layers
# (ROWQ=0), which is what matches the oracle (docs/DESIGN.md, D11 and section 12).
$(BUILD)/engine/transformer-ref.o: engine/transformer.s macros.inc engine/constants.inc
	@mkdir -p $(@D)
	$(AS) $(ASFLAGS) --defsym ROWQ=0 $< -o $@

# kt: the shipped engine. kt-exact: the same with the verification kernel.
$(T)/%.o: $(BUILD)/engine/%.o
	@mkdir -p $(T)
	$(OBJCOPY) $(PRIVATE:%=--globalize-symbol=%) $< $@

$(T)/kt.o: tests/kt.s macros.inc
	@mkdir -p $(T)
	$(AS) $(ASFLAGS) $< -o $@

$(T)/run.o: tests/run.s macros.inc engine/constants.inc
	@mkdir -p $(T)
	$(AS) $(ASFLAGS) $< -o $@

KERNELS := math matmul rowq head2
$(T)/kt: $(T)/kt.o $(KERNELS:%=$(T)/%.o)
	$(LD) -static $^ -o $@

$(T)/kt-exact: $(T)/kt.o $(patsubst %,$(T)/%.o,$(KERNELS:matmul=matmul-exact))
	$(LD) -static $^ -o $@

# run: the whole engine as a Linux program, as shipped. run-ref: the verification
# engine, upstream's arithmetic. run-exact: that with the verification kernel too.
# --gc-sections drops smp.s's bring-up code (.text.init), which needs the platform.
REF := $(ENGINE:transformer=transformer-ref)
$(T)/run: $(T)/run.o $(ENGINE:%=$(T)/%.o) $(T)/smp.o
	$(LD) -static --gc-sections $^ -o $@

$(T)/run-ref: $(T)/run.o $(REF:%=$(T)/%.o) $(T)/smp.o
	$(LD) -static --gc-sections $^ -o $@

$(T)/run-exact: $(T)/run.o $(patsubst %,$(T)/%.o,$(REF:matmul=matmul-exact)) $(T)/smp.o
	$(LD) -static --gc-sections $^ -o $@

test: $(T)/kt $(T)/kt-exact $(T)/run $(T)/run-ref $(T)/run-exact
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
	@echo "== the row-scaled kernel against its arithmetic in numpy, native and $(A55)"
	@python3 tests/rowq.py --driver $(T)/kt --model $(MODEL)
	@python3 tests/rowq.py --driver $(T)/kt --run "$(A55)"
	@sh tests/checks.sh $(BUILD)
	@echo "== parity with the oracle, verification engine (ROWQ=0) and kernel (EXACT=1)"
	@python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 1,4
	@echo "== parity with the oracle, verification engine (ROWQ=0), sdot kernel"
	@python3 tests/parity.py --run $(T)/run-ref --model $(MODEL) --threads 1,2,3,4,8
	@echo "== the shipped engine (row-scaled layers) against its recorded replies"
	@python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 1,2,3,4,8 --expected tests/expected/rowq

# The whole-engine comparisons on the real model under an emulated Cortex-A55:
# several minutes, so not part of `make test`.
test-a55: $(T)/run $(T)/run-ref $(T)/run-exact
	python3 tests/parity.py --run $(T)/run --model $(MODEL) --threads 4 --prefix "$(A55)" --expected tests/expected/rowq
	python3 tests/parity.py --run $(T)/run-ref --model $(MODEL) --threads 4 --prefix "$(A55)"
	python3 tests/parity.py --run $(T)/run-exact --model $(MODEL) --threads 4 --prefix "$(A55)"

# Record the shipped engine's replies: its arithmetic is its own (D11), so the
# host build at 1 and 4 threads is where they come from. Run after a change
# that is meant to change them, and say so in the commit.
refs: $(T)/run
	python3 tests/record_rowq.py --run $(T)/run --model $(MODEL)

# --- the image -------------------------------------------------------------
# BOARD=virt (QEMU, the default) or BOARD=radxa3w. EXACT=1 links the verification
# kernel and engine. NPU_CHECK=1, for the board: the cores compute every row and
# each result of the NPU is compared with theirs; /bench prints the counts.
# Every platform file is also assembled with clang and compared.
BOARD    ?= virt
EXACT    ?= 0
NPU_CHECK ?= 0
PLATFORM := boot fdt drivers runtime smp kernel serial npu
I        := $(BUILD)/$(BOARD)$(if $(filter 1,$(EXACT)),-exact)$(if $(filter 1,$(NPU_CHECK)),-check)
CHECKSYM := $(if $(filter 1,$(NPU_CHECK)),NPU_CHECK,NPU_CHECK_OFF)
BOARDSYM := $(if $(filter radxa3w,$(BOARD)),BOARD_RADXA3W,$(if $(filter virt-llm,$(BOARD)),BOARD_VIRT_LLM,BOARD_VIRT))
IMAGE_O  := $(PLATFORM:%=$(I)/%.o) $(ENGINE:%=$(I)/%.o)

$(I)/%.o: %.s macros.inc board.inc engine/constants.inc npu-list.inc
	@mkdir -p $(I)/clang
	$(AS) $(ASFLAGS) --defsym $(BOARDSYM)=1 --defsym $(CHECKSYM)=1 $< -o $@
	@$(CLANG) -Wa,-defsym,$(BOARDSYM)=1 -Wa,-defsym,$(CHECKSYM)=1 $< -o $(I)/clang/$*.o
	@$(OBJCOPY) -O binary -j .text -j .text.boot -j .text.init $@ $@.gas.bin && $(OBJCOPY) -O binary -j .text -j .text.boot -j .text.init $(I)/clang/$*.o $@.clang.bin \
	  && cmp $@.gas.bin $@.clang.bin || { echo "$<: GNU as and clang disagree"; rm -f $@; exit 1; }

$(I)/%.o: engine/%.s macros.inc engine/constants.inc
	@mkdir -p $(I)
	$(AS) $(ASFLAGS) --defsym EXACT=$(EXACT) --defsym ROWQ=$(if $(filter 1,$(EXACT)),0,1) $< -o $@

$(I)/image.elf: $(IMAGE_O) link.ld
	$(LD) -T link.ld --no-warn-rwx-segments $(IMAGE_O) -o $@
	@! $(CROSS)readelf -r $@ | grep -q R_AARCH64 || { echo "image has relocations"; exit 1; }

$(I)/image.img: $(I)/image.elf
	$(OBJCOPY) -O binary $< $@

image: $(I)/image.img
	@wc -c $<

# Boot the image in QEMU and compare with the oracle: KVM at 1, 4 and 7 cores,
# with a scripted console session. test-qemu-a55 adds an emulated Cortex-A55
# entered at EL1 and at EL2 (about 20 minutes).
QREF := tests/expected/$(if $(filter 1,$(EXACT)),parity,rowq)
test-qemu: $(I)/image.img
	python3 tests/qemu.py --image $< --model $(MODEL) --expected $(QREF)

test-qemu-a55: $(I)/image.img
	python3 tests/qemu.py --image $< --model $(MODEL) --expected $(QREF) --config a55-el2-4,a55-el1-4,a55-el2-1,a55-el1-1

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
	@$(CROSS)size $(IMAGE_O) | awk 'NR>1 {printf "%6d  %s\n", $$1, $$6}'
	@wc -c $< | awk '{printf "%6d  image\n", $$1}'

# Chat with the image in QEMU (KVM, 4 cores). Ctrl-A X leaves QEMU.
run: $(I)/image.img
	qemu-system-aarch64 -M virt -accel kvm -cpu host -smp 4 -m 2G -nographic \
	  -kernel $< -initrd $(MODEL) -append "$(ARGS)"

clean:
	rm -rf $(BUILD)/engine $(BUILD)/clang $(BUILD)/test $(BUILD)/virt* $(BUILD)/radxa3w*

.DELETE_ON_ERROR:
# What the card needs and this repository does not hold. Both targets check
# what they fetch against the sums of the files the card was tested with.
#
# make model: the Qwen3-0.6B checkpoint from Hugging Face (1.5 GB), exported to
# .asmbin v2 by upstream's exporter, which is cloned into build/upstream.
UPSTREAM     := https://github.com/alesha-pro/llm.asm
UPSTREAM_REV := 31ec3af03ce17c3179488357e24adcf0b3db738e
QWEN         := https://huggingface.co/Qwen/Qwen3-0.6B/resolve/c1899de289a04d12100db370d81485cdf75e47ca
QWEN_DIR     := models/qwen3-0.6b-bf16
MODEL_SHA    := 14dc92c18dfd4182be6627558f716b9e7c5ebf9bc657b0ff700304e5a6502796
model:
	@mkdir -p $(QWEN_DIR) $(BUILD)
	@test -d $(BUILD)/upstream || git clone -q $(UPSTREAM) $(BUILD)/upstream
	@git -C $(BUILD)/upstream checkout -q $(UPSTREAM_REV)
	@for f in config.json tokenizer.json model.safetensors; do \
	  test -s $(QWEN_DIR)/$$f || { echo "fetching $$f"; curl -L --fail -C - -o $(QWEN_DIR)/$$f.part $(QWEN)/$$f \
	    && mv $(QWEN_DIR)/$$f.part $(QWEN_DIR)/$$f; } || exit 1; done
	python3 $(BUILD)/upstream/scripts/export_weights.py --model-dir $(QWEN_DIR) --out $(MODEL) --scale-dtype fp16
	@echo "$(MODEL_SHA)  $(MODEL)" | sha256sum -c -

# make parts: the board's boot loader and device tree, out of Radxa's system
# image for the board (1.4 GB; RADXA_IMAGE=FILE if you have a copy).
PARTS := $(BUILD)/parts
parts:
	python3 tools/cardparts.py --out $(PARTS) $(if $(RADXA_IMAGE),--image $(RADXA_IMAGE))

# The SD card as an image file: the board's boot loader, and one partition with
# the image, the model, the device tree and U-Boot's script
# (docs/CARD-INTERNALS.md; docs/CARD.md is the step-by-step). The boot loader and the device
# tree are Radxa's and Rockchip's and are not in this repository: `make parts`
# fetches them, or CARD_REFS names a directory that has them.
CARD_REFS ?= $(PARTS)
CARD      := $(BUILD)/card/llm-radxa3w.img
card:
	@test -s $(MODEL) || { echo "no model at $(MODEL): run 'make model' first"; exit 1; }
	@test -s $(CARD_REFS)/loader-area.bin || { echo "no boot loader in $(CARD_REFS): run 'make parts' first"; exit 1; }
	@$(MAKE) --no-print-directory BOARD=radxa3w image
	@mkdir -p $(BUILD)/card
	python3 tools/mkcard.py --out $(CARD) --loader $(CARD_REFS)/loader-area.bin \
	  --ddr $(CARD_REFS)/ddr-test/region-1332.bin --image $(BUILD)/radxa3w/image.img --model $(MODEL) \
	  --dtb $(CARD_REFS)/rk3566-radxa-zero-3w-aic8800ds2.dtb --script sdcard/boot.cmd --settings sdcard/settings.txt \
	  --readme sdcard/README.txt --licence LICENSE

.PHONY: all test test-a55 refs test-qemu test-qemu-a55 test-serial test-serial-a55 size run clean image card model parts
