# Build the official RISC-V tests into $readmemh images. Used by: sim/run.sh official
#   make SUITES="rv32ui rv32um"
PREFIX ?= riscv64-unknown-elf-
BUILD  ?= ../build/riscv-tests
SUITES ?= rv32ui rv32um rv32ua
FLAGS   = -march=rv32ima -mabi=ilp32 -static -mcmodel=medany -nostdlib -nostartfiles \
          -Inotrap -Iisa/macros/scalar -T notrap/link.ld
COMMON  = notrap/riscv_test.h notrap/link.ld isa/macros/scalar/test_macros.h

all: $(foreach s,$(SUITES),$(patsubst isa/$(s)/%.S,$(BUILD)/$(s)-%.hex,$(wildcard isa/$(s)/*.S)))

define suite_rule
$(BUILD)/$(1)-%.elf: isa/$(1)/%.S $(COMMON)
	@mkdir -p $(BUILD)
	$(PREFIX)gcc $(FLAGS) -o $$@ $$<
endef
$(foreach s,$(SUITES),$(eval $(call suite_rule,$(s))))

%.hex: %.elf ../../sw/bin2hex.py
	$(PREFIX)objcopy -O binary $< $*.bin
	python3 ../../sw/bin2hex.py $*.bin $@

.PRECIOUS: %.elf
