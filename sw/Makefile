# Build the test programs into $readmemh images (one 32-bit word per line)
PREFIX ?= riscv64-unknown-elf-
AS_FLAGS = -march=rv32ima -mabi=ilp32 -nostdlib -nostartfiles -T link.ld

TESTS = test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei test_irq test_fault test_devices test_user test_super test_vm test_boot test_params test_matmul test_dma

all: $(TESTS:%=%.hex)

%.elf: %.S common.h link.ld
	$(PREFIX)gcc $(AS_FLAGS) -o $@ $<

%.hex: %.elf bin2hex.py
	$(PREFIX)objcopy -O binary $< $*.bin
	python3 bin2hex.py $*.bin $@
	$(PREFIX)objdump -d $< > $*.dis

.PRECIOUS: %.elf

# The bare-metal Rust programs (rust/); they need the riscv32im-unknown-none-elf target (rustup):
#   rust_demo   milestone 3: console, typed input, a test of all of the RAM (rust_demo_quick: 1 MB)
#   rust_accel  milestone 8: the accelerator, every size (rust_accel_quick: 65 sizes), with the
#               register code of the Linux driver (linux/matmul/matmul_regs.rs)
RUST_SRC = $(wildcard rust/src/*.rs rust/src/bin/*.rs) linux/matmul/matmul_regs.rs rust/Cargo.toml rust/link.ld rust/build.rs
rust: rust_demo.hex rust_demo_quick.hex rust_accel.hex rust_accel_quick.hex

RUST_OUT = riscv32im-unknown-none-elf/release
rust_demo.elf rust_accel.elf &: $(RUST_SRC)
	cd rust && cargo build --release -q --target-dir target/full
	cp rust/target/full/$(RUST_OUT)/m3_demo rust_demo.elf
	cp rust/target/full/$(RUST_OUT)/accel_test rust_accel.elf

rust_demo_quick.elf rust_accel_quick.elf &: $(RUST_SRC)
	cd rust && cargo build --release -q --features quick --target-dir target/quick
	cp rust/target/quick/$(RUST_OUT)/m3_demo rust_demo_quick.elf
	cp rust/target/quick/$(RUST_OUT)/accel_test rust_accel_quick.elf

rust_%.hex: rust_%.elf bin2hex.py
	$(PREFIX)objcopy -O binary $< rust_$*.bin
	python3 bin2hex.py rust_$*.bin $@
	$(PREFIX)objdump -d $< > rust_$*.dis

clean:
	rm -f *.elf *.bin *.hex *.dis
	rm -rf rust/target
