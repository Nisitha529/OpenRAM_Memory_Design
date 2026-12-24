#!/bin/bash
# Build Linux without virtual memory for the SoC (milestone 4) with Buildroot: a toolchain for
# RV32IMA (uClibc-ng), the kernel and BusyBox. The result, output/images/Image, holds the kernel
# and its RAM disk; run it with
#   sim/run.sh harness --load 0x80000000 <BR_TOP>/output/images/Image --input -
# The boot ROM hands the kernel the device tree (sw/boot/devicetree.py).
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
sed "s|@HERE@|$HERE|" "$HERE/buildroot.defconfig" > "$TOP/rv32soc_defconfig"
make -C buildroot-$VERSION O="$TOP/output" BR2_DEFCONFIG="$TOP/rv32soc_defconfig" defconfig
make -C buildroot-$VERSION O="$TOP/output"
ls -la "$TOP/output/images"
