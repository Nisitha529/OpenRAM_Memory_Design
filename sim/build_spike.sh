#!/bin/bash
# Build Spike, the reference RISC-V simulator, and the dtc it needs, from source:
#   sim/build_spike.sh [folder]        default /data/spike
# Takes about 6 GB while building and about 110 MB afterwards.
# Everything stays inside the folder; delete it to remove Spike. Needs g++ with C++20,
# make, flex and bison. JOBS=<n> sets the number of parallel jobs (default 6).
# sim/run.sh spike uses <folder>/install/bin/spike.
set -e
HERE="${1:-/data/spike}"
mkdir -p "$HERE"
HERE="$(cd "$HERE" && pwd)"
SPIKE_COMMIT=54903acfd2d03341609eda9ceb103e01ccc0ec0b   # riscv-isa-sim, 2026-12-18
DTC_TAG=v1.8.1
JOBS=${JOBS:-6}
mkdir -p "$HERE/src"
[ -d "$HERE/src/dtc" ] || git clone -q https://git.kernel.org/pub/scm/utils/dtc/dtc.git "$HERE/src/dtc"
[ -d "$HERE/src/riscv-isa-sim" ] || git clone -q https://github.com/riscv-software-src/riscv-isa-sim.git "$HERE/src/riscv-isa-sim"
git -C "$HERE/src/dtc" checkout -q $DTC_TAG
git -C "$HERE/src/riscv-isa-sim" checkout -q $SPIKE_COMMIT
git -C "$HERE/src/riscv-isa-sim" submodule --quiet update --init --depth 1 berkeley-softfloat-3 || git -C "$HERE/src/riscv-isa-sim" submodule --quiet update --init berkeley-softfloat-3

make -s -C "$HERE/src/dtc" -j "$JOBS" NO_PYTHON=1 NO_YAML=1 PREFIX="$HERE/install" dtc
mkdir -p "$HERE/install/bin"
cp "$HERE/src/dtc/dtc" "$HERE/install/bin/"

export PATH="$HERE/install/bin:$PATH"
mkdir -p "$HERE/build" && cd "$HERE/build"
# Boost is only used for a remote debug socket
[ -f Makefile ] || "$HERE/src/riscv-isa-sim/configure" --prefix="$HERE/install" --without-boost --without-boost-asio --without-boost-regex
# Spike treats warnings as errors; GCC 11 wrongly reports one value as "maybe uninitialized"
make -j "$JOBS" CXXFLAGS=-Wno-error=maybe-uninitialized
make install CXXFLAGS=-Wno-error=maybe-uninitialized
# The debug information and object files take 5 GB and are not needed to run it
strip "$HERE/install/bin/"* "$HERE/install/lib/"*.so 2>/dev/null || true
cd "$HERE" && rm -rf "$HERE/build"
"$HERE/install/bin/spike" --help 2>&1 | head -1
echo "SPIKE BUILD OK: $HERE/install/bin/spike"
