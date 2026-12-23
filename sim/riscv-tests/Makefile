# Build the official RISC-V tests into $readmemh images. Used by: sim/run.sh official
#   make SUITES="rv32ui rv32um"
PREFIX ?= riscv64-unknown-elf-
BUILD  ?= ../build/riscv-tests$(if $(filter-out p,$(ENV)),-$(ENV))
SUITES ?= rv32ui rv32um rv32ua rv32mi
# Start-up code: ENV=p, the official one (env/p), or ENV=timer, ours with a timer
# interrupt every few hundred cycles (timer/). Both with our memory map (link.ld).
ENV    ?= p
ENVDIR  = $(if $(filter p,$(ENV)),env/p,$(ENV))
FLAGS   = -march=rv32ima -mabi=ilp32 -static -mcmodel=medany -nostdlib -nostartfiles \
          -I$(ENVDIR) -Iisa/macros/scalar -T link.ld
COMMON  = $(ENVDIR)/riscv_test.h env/p/riscv_test.h env/encoding.h link.ld isa/macros/scalar/test_macros.h

HEX = $(foreach s,$(SUITES),$(patsubst isa/$(s)/%.S,$(BUILD)/$(s)-%.hex,$(wildcard isa/$(s)/*.S)))
# Spike needs the .elf files
all: $(HEX) $(HEX:.hex=.elf)

define suite_rule
$(BUILD)/$(1)-%.elf: isa/$(1)/%.S $(COMMON)
	@mkdir -p $(BUILD)
	$(PREFIX)gcc $(FLAGS) -o $$@ $$<
endef
$(foreach s,$(SUITES),$(eval $(call suite_rule,$(s))))

%.hex: %.elf ../../sw/bin2hex.py
	$(PREFIX)objcopy -O binary $< $*.bin
	python3 ../../sw/bin2hex.py $*.bin $@

.SECONDARY:
