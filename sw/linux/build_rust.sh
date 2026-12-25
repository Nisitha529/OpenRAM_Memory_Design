#!/bin/bash
# Build Linux with Rust for the SoC (milestone 7): Linux 6.18.7 with rust-rv32-6.18.patch, built with
# LLVM, with the Rust samples rust_minimal and rust_print as modules in the RAM disk.
#   sw/linux/build_rust.sh      the result is <RK_TOP>/build/arch/riscv/boot/Image; run it with
#                               sim/run.sh linux-rust (OpenSBI comes from sw/linux/build.sh mmu)
# Needs the milestone-6 Buildroot build first (sw/linux/build.sh mmu): its kernel source download, its
# kernel configuration and its BusyBox RAM disk.
#   RK_TOP   where the tools and the build go (default /data/rust-kernel). The first run downloads
#            LLVM from kernel.org (130 MB) and Rust 1.91.1 with rustup (next to the default
#            toolchain, which stays), and builds bindgen: about half an hour.
# Tool versions: Linux 6.18.7 needs LLVM 15, rustc 1.78 and bindgen 0.65.1 or newer; these are of its
# time (late 2025), so that its Rust code, which uses unstable compiler features, builds.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=${RK_TOP:-/data/rust-kernel}
BR=${BR_TOP:-/data/buildroot}
LLVM_VERSION=21.1.8
RUST_VERSION=1.91.1
BINDGEN_VERSION=0.72.1
KERNEL=linux-6.18.7
L=$TOP/llvm/llvm-$LLVM_VERSION-x86_64
mkdir -p "$TOP/dl"

# 1. LLVM (clang, lld, libclang), prebuilt for kernel builds; checked against kernel.org's list
if [ ! -x "$L/bin/clang" ]; then
  f=llvm-$LLVM_VERSION-x86_64.tar.xz
  ( cd "$TOP/dl" && curl -fsSLO https://mirrors.edge.kernel.org/pub/tools/llvm/files/$f &&
    curl -fsSL https://mirrors.edge.kernel.org/pub/tools/llvm/files/sha256sums.asc -o sha256sums.asc &&
    grep " $f\$" sha256sums.asc | sha256sum -c - )
  mkdir -p "$TOP/llvm" && tar -xf "$TOP/dl/$f" -C "$TOP/llvm"
fi
# 2. Rust of the kernel's time, with its library source (the kernel builds core itself)
rustup toolchain install $RUST_VERSION --profile minimal --component rust-src
# 3. bindgen, against that libclang
export LIBCLANG_PATH=$L/lib
[ -x "$TOP/cargo/bin/bindgen" ] ||
  cargo install bindgen-cli --version $BINDGEN_VERSION --locked --root "$TOP/cargo"
KMAKE="make ARCH=riscv LLVM=$L/bin/ RUSTC=$(rustup which --toolchain $RUST_VERSION rustc) BINDGEN=$TOP/cargo/bin/bindgen"

# 4. The kernel source (Buildroot's download) with the patch
if [ ! -d "$TOP/src/$KERNEL" ]; then
  mkdir -p "$TOP/src" && tar -xf "$BR/buildroot-2026.11/dl/linux/$KERNEL.tar.xz" -C "$TOP/src"
  patch -d "$TOP/src/$KERNEL" -p1 < "$HERE/rust-rv32-6.18.patch"
fi
cd "$TOP/src/$KERNEL"
$KMAKE rustavailable

# 5. The milestone-6 configuration, plus modules, Rust and the two samples
mkdir -p "$TOP/build"
cp "$BR/output-mmu/build/$KERNEL/.config" "$TOP/build/.config"
scripts/config --file "$TOP/build/.config" --enable MODULES --enable MODULE_UNLOAD --enable RUST \
  --enable SAMPLES --enable SAMPLES_RUST --module SAMPLE_RUST_MINIMAL --module SAMPLE_RUST_PRINT \
  --set-str INITRAMFS_SOURCE "$TOP/initramfs.cpio" --set-str LOCALVERSION "-rust"
$KMAKE O="$TOP/build" olddefconfig

# 6. Two passes: the kernel and the modules with Buildroot's RAM disk; then the modules appended to
#    it in /lib/modules (Linux unpacks cpio archives laid one after another), and the kernel linked again
cp "$BR/output-mmu/images/rootfs.cpio" "$TOP/initramfs.cpio"
$KMAKE O="$TOP/build" -j"$(nproc)"
rm -rf "$TOP/modroot" && mkdir -p "$TOP/modroot/lib/modules"
cp "$TOP/build/samples/rust/"*.ko "$TOP/modroot/lib/modules/"
( cd "$TOP/modroot" && find lib | cpio -o -H newc --owner=0:0 --quiet > "$TOP/modules.cpio" )
cat "$BR/output-mmu/images/rootfs.cpio" "$TOP/modules.cpio" > "$TOP/initramfs.cpio"
$KMAKE O="$TOP/build" -j"$(nproc)"
ls -la "$TOP/build/arch/riscv/boot/Image" "$TOP/build/samples/rust/"*.ko
