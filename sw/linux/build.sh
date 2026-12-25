#!/bin/bash
# Build Linux for the SoC with Buildroot: a toolchain for RV32IMA (uClibc-ng), the kernel and
# BusyBox.
#   sw/linux/build.sh        milestone 4: Linux without virtual memory, in machine mode
#                            (buildroot.defconfig, linux-nommu.config), into <BR_TOP>/output.
#                            output/images/Image holds the kernel and its RAM disk:
#                            sim/run.sh linux, or sim/run.sh harness --load 0x80000000 <Image>
#   sw/linux/build.sh mmu    milestone 6: OpenSBI, and Linux with virtual memory in supervisor
#                            mode (buildroot-mmu.defconfig, linux-mmu.config), into
#                            <BR_TOP>/output-mmu: images/fw_jump.bin goes to 0x8000_0000,
#                            images/Image to 0x8040_0000 (sim/run.sh linux-mmu)
# The boot ROM hands the first program the device tree (sw/boot/devicetree.py).
#   BR_TOP   where Buildroot and its output go (default /data/buildroot); downloads a few hundred
#            MB the first time, and the first build takes about an hour
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
VERSION=2026.11
TOP=${BR_TOP:-/data/buildroot}
mkdir -p "$TOP"
cd "$TOP"
if [ ! -d buildroot-$VERSION ]; then
  curl -LO https://buildroot.org/downloads/buildroot-$VERSION.tar.xz
  tar xf buildroot-$VERSION.tar.xz
fi
# Buildroot never marks RISC-V without F as soft-float, so uClibc-ng would be built for an FPU
# (its fenv code uses frrm, which the assembler refuses): buildroot-uclibc-no-fpu.patch fixes that
if ! grep -q UCLIBC_NO_FPU buildroot-$VERSION/package/uclibc/uclibc.mk; then
  patch -d buildroot-$VERSION -p1 < "$HERE/buildroot-uclibc-no-fpu.patch"
fi

case "${1:-}" in
  "")  CFG=buildroot.defconfig;     OUT="$TOP/output";     DEF="$TOP/rv32soc_defconfig" ;;
  mmu) CFG=buildroot-mmu.defconfig; OUT="$TOP/output-mmu"; DEF="$TOP/rv32soc_mmu_defconfig" ;;
  *)   echo "usage: $0 [mmu]"; exit 1 ;;
esac
sed "s|@HERE@|$HERE|" "$HERE/$CFG" > "$DEF"
make -C buildroot-$VERSION O="$OUT" BR2_DEFCONFIG="$DEF" defconfig
make -C buildroot-$VERSION O="$OUT"
ls -la "$OUT/images"
