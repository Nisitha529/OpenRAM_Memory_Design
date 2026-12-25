# Build the test programs into $readmemh images (one 32-bit word per line)
PREFIX ?= riscv64-unknown-elf-
AS_FLAGS = -march=rv32ima -mabi=ilp32 -nostdlib -nostartfiles -T link.ld

TESTS = test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei test_irq test_fault test_devices test_user test_super test_vm test_boot test_params test_matmul

all: $(TESTS:%=%.hex)

%.elf: %.S common.h link.ld
	$(PREFIX)gcc $(AS_FLAGS) -o $@ $<

%.hex: %.elf bin2hex.py
	$(PREFIX)objcopy -O binary $< $*.bin
	python3 bin2hex.py $*.bin $@
	$(PREFIX)objdump -d $< > $*.dis

.PRECIOUS: %.elf

# The bare-metal Rust program (rust/, milestone 3): rust_demo tests all of the RAM,
# rust_demo_quick 1 MB of it. Needs the riscv32im-unknown-none-elf target (rustup).
RUST_SRC = $(wildcard rust/src/*.rs) rust/Cargo.toml rust/link.ld rust/build.rs
rust: rust_demo.hex rust_demo_quick.hex

rust_demo.elf: $(RUST_SRC)
	cd rust && cargo build --release -q --target-dir target/full
	cp rust/target/full/riscv32im-unknown-none-elf/release/m3_demo $@

rust_demo_quick.elf: $(RUST_SRC)
	cd rust && cargo build --release -q --features quick --target-dir target/quick
	cp rust/target/quick/riscv32im-unknown-none-elf/release/m3_demo $@

rust_demo%.hex: rust_demo%.elf bin2hex.py
	$(PREFIX)objcopy -O binary $< rust_demo$*.bin
	python3 bin2hex.py rust_demo$*.bin $@
	$(PREFIX)objdump -d $< > rust_demo$*.dis

clean:
	rm -f *.elf *.bin *.hex *.dis
	rm -rf rust/target
