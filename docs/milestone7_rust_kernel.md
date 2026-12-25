# Milestone 7: Rust in the Kernel

**Written:** 2026-12-25
**Part of:** [ROADMAP.md](ROADMAP.md), software step 1
**Finished when:** a patched 32-bit kernel with `CONFIG_RUST=y` boots and loads a Rust sample module.

**Status (2026-12-25): finished.** The kernel with Rust boots on the SoC and loads both Rust sample modules (sections
5 and 6). The kernel is 6.18.7, not 7.3, and it runs on the SoC rather than in QEMU (section 2).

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

---

## 5. What was built

| Item | What it is |
|---|---|
| Tools | LLVM 21.1.8 from kernel.org in `/data/rust-kernel/llvm` (its SHA-256 checked against kernel.org's list), Rust 1.91.1 with `rust-src` through rustup (the default toolchain, 1.100.1, stays), bindgen 0.72.1 in `/data/rust-kernel/cargo`. `make rustavailable` accepts them |
| Kernel | Linux 6.18.7 (Buildroot's download) with `sw/linux/rust-rv32-6.18.patch`, built with `LLVM=1`: the milestone-6 configuration plus modules, `CONFIG_RUST=y` and the samples `rust_minimal` and `rust_print` as modules, in `/data/rust-kernel/build` |
| RAM disk | Buildroot's BusyBox RAM disk of milestone 6, with a second small cpio archive holding the two `.ko` files in `/lib/modules` appended (Linux unpacks archives laid one after another) |
| Script | `sw/linux/build_rust.sh` does all of it again (and skips what exists) |
| Run | `sim/run.sh linux-rust`: OpenSBI of milestone 6, this kernel; logs in, `insmod` both samples, `lsmod`, `rmmod rust_minimal`, and passes when the sample's init and exit messages appear |

Neither the Rust code nor the kernel contains a compressed instruction (checked in the objects); the core has none.

**Two problems the appendix D patch did not cover**

| Problem | Where it showed | Fix (now in the patch) |
|---|---|---|
| The kernel crate's debugfs code uses 64-bit atomics (`AtomicI64`, `AtomicU64`), which a 32-bit RISC-V target does not have | The kernel did not compile | Those two are compiled only where the target has 64-bit atomics |
| rustc's riscv32 targets default to the small code model, which addresses data with absolute `lui` instructions. The 32-bit kernel is built "medlow", and its module loader refuses absolute addresses in modules; C modules are therefore built with `-mcmodel=medany`, but Rust modules were not | The kernel booted, but `insmod` failed: "can not be addressed by the 32-bit offset from PC" | Rust modules get `-Ccode-model=medium`; the modules now hold only PC-relative addresses |

---

## 6. Results

`sim/run.sh linux-rust` on the dedicated Verilator program: OpenSBI, then `Linux rv32soc 6.18.7-rust ... riscv32`.

| Step | What the console showed |
|---|---|
| `insmod /lib/modules/rust_minimal.ko` | `Rust minimal sample (init)`, `Am I built-in? false` |
| `insmod /lib/modules/rust_print.ko` | Every log level with and without arguments, `dbg!` with file and line, and `Arc<dyn Display> says 42` / `says hello, world` (trait objects and reference counting work) |
| `lsmod` | `rust_print` and `rust_minimal`, 12 KB each |
| `rmmod rust_minimal` | `My numbers are [72, 108, 200]` (a Rust `KVec` built at init), `Rust minimal sample (exit)` |

The whole run takes 817 million cycles (about 12 minutes); no warning, oops or fault in the log. The hardware did not
change for this milestone: the core of milestone 6 runs code from two compilers now, GCC (OpenSBI, BusyBox) and LLVM
(the kernel, its Rust code).

**Next:** milestone 8, the Rust driver for the accelerator, polling. Its register logic already works bare-metal
(`sw/rust/`); it becomes a platform driver with a `/dev` node, built the same way as these samples.
