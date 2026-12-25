# Milestone 7: Rust in the Kernel (plan)

**Written:** 2026-12-25
**Part of:** [ROADMAP.md](ROADMAP.md), software step 1
**Finished when:** a patched 32-bit kernel with `CONFIG_RUST=y` boots and loads a Rust sample module.

---

## 1. What is needed

The requirements document asks for the kernel built with `LLVM=1` (clang and lld instead of GCC) and the patch of its
appendix D, which allows Rust on RV32, keeps compressed instructions out of Rust code and maps 64-bit division to the
same panicking stubs as 32-bit PowerPC.

| Tool | On this machine | What to do |
|---|---|---|
| clang | 14 (Ubuntu) | Too old for current kernels. A prebuilt LLVM from kernel.org (clang, lld, libclang; no root needed) in `/data` |
| ld.lld | Missing | Comes with that LLVM |
| rustc | 1.100.1 (rustup) | Probably newer than a 2025 kernel accepts; the kernel names the versions it was tested with. rustup can install the matching one next to it |
| rust-src, `riscv32imac-unknown-none-elf` | Missing | `rustup component add` / `rustup target add` (small downloads) |
| bindgen | Missing | `cargo install bindgen-cli`, built against the LLVM above |

**Checked on 2026-12-25 (nothing downloaded yet):**

| Item | Finding |
|---|---|
| Linux 6.18.7's minimum versions | LLVM 15, rustc 1.78, bindgen 0.65.1 (`scripts/min-tool-version.sh`) |
| The patch | Adapted to 6.18.7 and stored as `sw/linux/rust-rv32-6.18.patch`; it applies cleanly (tried with `patch --dry-run`). 6.18.7 has no 32-bit PowerPC block to share, so the 64-bit division stubs are added as their own blocks, as for 32-bit ARM |
| Prebuilt LLVM on kernel.org | Versions up to 23.1.8; 21.1.8 is 130 MB packed. 21 is the LLVM that the Rust compilers of late 2025 use, the time of 6.18 |
| rustc | 1.100.1 is installed; a 2025 kernel's Rust code uses unstable features that change, so a compiler of 6.18's time (1.91) is the safer start, installed next to it with rustup |

## 2. Choices

| Question | Options | Recommendation |
|---|---|---|
| Which kernel | 6.18.7 (what milestones 4 and 6 run, already downloaded) or 7.3 (what the requirements and the patch are written against) | 7.3 if it is out and its Rust needs match the toolchain; otherwise 6.18.7 with the patch adapted (it touches four small places) |
| Where to run it | QEMU (the requirements' plan; not installed) or the SoC on the dedicated Verilator program | The SoC: everything for it exists now (milestone 6), and a boot is about ten minutes |
| How to build | By hand with `LLVM=1`, or Buildroot | By hand for the kernel (Buildroot's kernel build uses GCC); reuse Buildroot's BusyBox RAM disk and OpenSBI |

## 3. Steps

1. Toolchain: LLVM, the matching rustc with `rust-src`, bindgen; `make LLVM=1 rustavailable` must say yes.
2. The kernel with the patch, `CONFIG_RUST=y`, the milestone-6 settings, and the Rust samples as modules or built in.
3. Boot it on the SoC; load the sample (`insmod`, or see its message at boot when built in).
4. Record the steps in `sw/linux/` as a script, as for milestones 4 and 6.

## 4. Before starting

The downloads are a few hundred megabytes (LLVM about 150 MB packed, the kernel source about 140 MB), and building
bindgen and the kernel takes an hour or so of all cores. Per the standing rule, that runs at night or with your
go-ahead.
