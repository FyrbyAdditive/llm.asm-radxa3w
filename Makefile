# llm.asm-pi -- M0: toolchain check only. Grows with the milestones in docs/PLAN.md.
AS      := as
ASFLAGS := -march=armv8.2-a+dotprod
BUILD   := build
QEMU    := qemu-system-aarch64 -M virt -cpu cortex-a76 -m 256 -nographic

all: $(BUILD)/hello.img

$(BUILD)/hello.img: tests/hello.s
	@mkdir -p $(BUILD)
	$(AS) $(ASFLAGS) $< -o $(BUILD)/hello.o
	ld -Ttext=0 -e _start $(BUILD)/hello.o -o $(BUILD)/hello.elf
	objcopy -O binary $(BUILD)/hello.elf $@

run: $(BUILD)/hello.img
	$(QEMU) -kernel $<

size: $(BUILD)/hello.img
	@wc -c $<

clean:
	rm -rf $(BUILD)/hello*

.PHONY: all run size clean
