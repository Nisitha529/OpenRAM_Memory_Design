# Linux without virtual memory (milestone 4)

Linux runs on the SoC without an MMU: the kernel in machine mode (no OpenSBI), its programs in
user mode. Mainline Linux allows this for 32-bit RISC-V, and Buildroot has a configuration for
QEMU's `virt` board (`qemu_riscv32_nommu_virt_defconfig`). The SoC has the same address map and
a boot ROM that hands over like QEMU's, so that configuration is the starting point.

| File | What it is |
|---|---|
| `buildroot.defconfig` | Buildroot settings: RV32IMA without compressed instructions or floating point, no MMU, uClibc-ng, kernel 6.18.7, BusyBox in a RAM disk built into the kernel |
| `linux-nommu.config` | Kernel settings: no MMU, no C extension, no FPU, one hart, the CLINT, the PLIC and the 8250 UART; no virtio or network |
| `build.sh` | Downloads Buildroot (2026.11), applies the patch below, and builds everything |
| `buildroot-uclibc-no-fpu.patch` | Buildroot never marks RISC-V without the F extension as soft-float, so uClibc-ng would be built for an FPU; this makes it build without one |

Build (the first time it downloads a few hundred MB and takes about an hour):

    sw/linux/build.sh                 # into /data/buildroot; BR_TOP=<dir> to put it elsewhere

Run on the dedicated Verilator program; the boot ROM at `0x1000` hands the kernel the device tree
(`sw/boot/devicetree.py`), and the console is the UART:

    sim/run.sh harness --load 0x80000000 /data/buildroot/output/images/Image --input -

Log in as `root` (no password). `--stop-on 'login:'` ends the run when the login prompt appears.
`sim/run.sh linux` does it all without you: it boots, logs in, runs `uname -a`, reads `/proc/cpuinfo` and
`/proc/interrupts`, and passes when the shell computes `$((6*7))`.

Result (2026-12-24): the kernel boots from the boot ROM, finds the CLINT, the PLIC and the UART (a 16550A), runs
`/init` in user mode, and the shell answers after about 380 million cycles, under 4 minutes on the dedicated Verilator
program. `/proc/cpuinfo` reports `rv32ima_zicsr_zifencei_zaamo_zalrsc` and `mmu: none`.

# Linux with virtual memory (milestone 6), with Rust (milestone 7) and with the accelerator's driver (8 and 9)

| File | What it is |
|---|---|
| `buildroot-mmu.defconfig` | Buildroot settings for milestone 6: as above, but with the MMU, and OpenSBI 1.6 (generic platform, `fw_jump`) built for RV32IMA |
| `linux-mmu.config` | Kernel settings: Sv32, supervisor mode, the timer through SBI calls, the PLIC's supervisor context, tmpfs, an uncompressed RAM disk |
| `rust-rv32-6.18.patch` | Rust on 32-bit RISC-V for Linux 6.18.7: the requirements document's patch, adapted, plus two fixes found here (64-bit atomics in debugfs; the code model of Rust modules) |
| `build_rust.sh` | Milestones 7 to 9: downloads LLVM (kernel.org) and Rust 1.91.1 (rustup), builds bindgen, then the kernel with Rust into /data/rust-kernel. In its RAM disk: the Rust samples and the accelerator's driver as modules, and the driver's tests |
| `matmul/matmul_accel.rs`, `matmul/matmul_regs.rs` | The accelerator's driver: the part that talks to the kernel, and the part that talks to the registers |
| `matmul/matmul.h` | The driver's interface for programs: `/dev/matmul0` and its two `ioctl` calls |
| `matmul/matmul_test.c` | `matmul_test`: random matrices of every size in every mode of the driver, wrong requests, and how long the largest job takes |
| `matmul/matmul_busy.sh` | `matmul_busy`: every size by DMA while four other programs run |

Build and run:

    sw/linux/build.sh mmu             # OpenSBI, the kernel, BusyBox: /data/buildroot/output-mmu/images
    sim/run.sh linux-mmu 10           # ten boots to a shell, each with its own memory timing
    sw/linux/build_rust.sh            # after build.sh mmu: the kernel with Rust, /data/rust-kernel/build
    sim/run.sh linux-rust             # boots it, insmod / lsmod / rmmod of the Rust samples
    sim/run.sh linux-matmul           # boots it with the real accelerator: insmod, matmul_test, rmmod
    sim/run.sh linux-matmul busy      # the same with matmul_busy

By hand, in the booted Linux:

    insmod /lib/modules/matmul_accel.ko
    matmul_test -q                    # a few sizes; "matmul_test -q dma" for DMA only
    grep matmul /proc/interrupts

Results: [docs/milestone6_full_linux.md](../../docs/milestone6_full_linux.md) (ten boots, 876 to 880 million
cycles each), [docs/milestone7_rust_kernel.md](../../docs/milestone7_rust_kernel.md) (both Rust samples load and
run) and [docs/milestone8_rust_driver.md](../../docs/milestone8_rust_driver.md) (the accelerator's driver).
