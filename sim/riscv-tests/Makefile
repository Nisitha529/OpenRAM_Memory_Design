# Build the official RISC-V tests into $readmemh images. Used by: sim/run.sh official
#   make SUITES="rv32ui rv32um"
PREFIX ?= riscv64-unknown-elf-
BUILD  ?= ../build/riscv-tests$(if $(filter-out p,$(ENV)),-$(ENV))
SUITES ?= rv32ui rv32um rv32ua rv32mi rv32si
# Start-up code: ENV=p, the official one (env/p); ENV=timer, ours with a timer interrupt
# every few hundred cycles (timer/); or ENV=v, the official virtual-memory one (env/v): a
# small kernel in supervisor mode pages the test, which runs in user mode, in on demand. All
# with our memory map (link.ld; link_v.ld for env/v). env/v is C: its vm.c holds an fssr
# instruction as data, so it is assembled with F in -march (nothing runs it). ENTROPY seeds
# its choice of physical pages; here it comes from the test's name.
ENV    ?= p
ENVDIR  = $(if $(filter p v,$(ENV)),env/$(ENV),$(ENV))
LINK    = $(if $(filter v,$(ENV)),link_v.ld,link.ld)
FLAGS   = -march=rv32ima$(if $(filter v,$(ENV)),f) -mabi=ilp32 -static -mcmodel=medany -nostdlib -nostartfiles \
          -I$(ENVDIR) -Ienv -Iisa/macros/scalar -T $(LINK)
VSRC    = $(if $(filter v,$(ENV)),-std=gnu99 -O2 -ffreestanding -Ilibc env/v/entry.S env/v/vm.c env/v/string.c)
COMMON  = $(ENVDIR)/riscv_test.h env/p/riscv_test.h env/encoding.h $(LINK) isa/macros/scalar/test_macros.h \
          $(if $(filter v,$(ENV)),env/v/entry.S env/v/vm.c env/v/string.c)
entropy = $(if $(filter v,$(ENV)),-DENTROPY=0x$(shell echo $(1) | md5sum | cut -c 1-7))

HEX = $(foreach s,$(SUITES),$(patsubst isa/$(s)/%.S,$(BUILD)/$(s)-%.hex,$(wildcard isa/$(s)/*.S)))
# Spike needs the .elf files
all: $(HEX) $(HEX:.hex=.elf)

define suite_rule
$(BUILD)/$(1)-%.elf: isa/$(1)/%.S $(COMMON)
	@mkdir -p $(BUILD)
	$(PREFIX)gcc $(FLAGS) $$(call entropy,$$*) $(VSRC) -o $$@ $$<
endef
$(foreach s,$(SUITES),$(eval $(call suite_rule,$(s))))

%.hex: %.elf ../../sw/bin2hex.py
	$(PREFIX)objcopy -O binary $< $*.bin
	python3 ../../sw/bin2hex.py $*.bin $@

.SECONDARY:
