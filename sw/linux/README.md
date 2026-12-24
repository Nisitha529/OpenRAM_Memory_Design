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
