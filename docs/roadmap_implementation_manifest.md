# ROADMAP implementation manifest

**Current HEAD:** `2b975a1` — *Completion_upto_4th_stage* (2026-12-23)  
**Previous checkpoint:** `9f3bf8f` — *atom_related_changws* (2026-12-21)  
**Roadmap document:** `docs/ROADMAP.md`, updated 2026-12-23

This manifest covers the two commits added after the previous checkpoint:

| Commit | Date | What it added |
|---|---|---|
| `a965680` | 2026-12-22 | Write-through L1D, `fence.i`, cache tag changes needed by the later 64 MB map |
| `2b975a1` | 2026-12-23 | Interrupts + CLINT, `fence.i` core/SoC completion, access faults, user mode, 64 MB address map and rebuilt tag macros, CLINT/PLIC/UART, boot ROM + device tree, dedicated Verilator harness, tests and software scaffolding |

There were no uncommitted changes before this manifest was created (this manifest itself is new and uncommitted).

---

## 1. What the roadmap now says is done

| Part | Status at HEAD |
|---|---|
| Core step 1: `jalr` fix, divider cancel | Done (2026-12-16) |
| Core step 2: traps, machine-mode CSRs, `ecall`/`ebreak`/`mret`/`wfi` | Done (2026-12-18) |
| Core step 3: atomics, interrupts, `fence.i` | Done (atomics 12-21, `fence.i` 12-22, interrupts 12-23) |
| Core step 4: access faults, user mode | Done (2026-12-23) |
| Core step 5: supervisor mode + Sv32 | Not done |
| Core step 6: `misa`, `time`, OpenSBI expectations | Not done |
| Core step 7: out-of-order | Not done |
| Memory steps 1-3: write-through L1D, L1I empty for `fence.i`, 64 MB map at `0x8000_0000` | Done |
| Memory steps 4-7: translation, larger caches, L1D maintenance, non-blocking cache | Not done in this repository/experiments only |
| Devices step 1: trace port | Done (2026-12-20) |
| Devices step 2: CLINT | Done (2026-12-23) |
| Devices step 3: QEMU map, 16550 UART, PLIC | Done (2026-12-23) |
| Devices step 4: boot ROM + device tree | Done (2026-12-23) |
| Devices step 5: accelerator interrupt | Not done |
| Software step 2: bare-metal Rust program | Done (2026-12-23) |
| Software step 3: Linux without MMU | Not done — this is the current software task |
| Software steps 4-6: OpenSBI/full Linux, Rust driver polling, Rust driver with interrupts+DMA | Not done |
| Simulation steps 1-5: Verilator, official tests, Spike trace, timer-interrupt runs, dedicated harness | Done (harness 2026-12-23) |
| Simulation step 6: out-of-order comparison | Not done |
| Chip: tag before milestone 3 and OpenLane run of the SoC | Not done |

Milestones 1, 2 and 3 are therefore complete. The **hardware** for milestone 4 is complete
(user mode, boot ROM/device tree, Verilator harness); the Linux-without-MMU software is the
remaining milestone-4 item.

---

## 2. Changes by roadmap area and files

Paths are relative to the repository root.

### 2.1 Core interrupts and timer interrupt (ISA/TRAP-6, SOC-1)

- `rtl/core/csr.v` — `mie`/`mip`, interrupt eligibility, priority, interrupt cause,
  interrupt-bit in `mcause`, mode tracking, `mcounteren`.
- `rtl/core/controller.v` — interrupt attached to the EX instruction (rule 4), cause
  selection, trap entry for interrupts, redirect/fence.i handling, access-fault checks.
- `rtl/core/riscv_module.v`, `rtl/core/top_module.v` — interrupt input ports and SoC
  address-map inputs; expose `fence.i` and interrupt controls.
- `rtl/core/c_id_iex.v`, `rtl/core/c_iex_im.v`, `rtl/core/datapath.v`,
  `rtl/core/if_id.v`, `rtl/core/trace.v` — carry access-fault, privilege and interrupt
  information through the pipeline; trace marks interrupts.
- `rtl/soc/clint.v` — new SiFive-compatible CLINT: `msip`, `mtimecmp`, `mtime`; drives
  software and timer interrupt outputs.
- `rtl/soc/riscv_soc.v` — device bus, CLINT/PLIC/UART integration, address map, boot ROM,
  `fence.i` L1I invalidation, interrupt wiring.
- Tests: `sw/test_irq.S`, `sim/riscv-tests/timer/riscv_test.h`, `sim/tb_soc.v`,
  `sim/run.sh`, `sim/compare_trace.py`, `sim/random_test.py`, `sim/tb_params.v`.

### 2.2 `fence.i` and write-through L1D (ISA-5, memory steps 1-2)

- `cache/configs/l1d.py` — write policy changed to write-through; no dirty bit; L1D tags
  re-sized for the later address-map change.
- `cache/output/l1d/l1d.v`, `cache/output/l1d/l1d_tag_array_config.py`,
  `cache/output/l1d/l1d.log` — regenerated L1D controller.
- `cache/sram/l1d_tag_array/**`, `cache/sram_sky130/l1d_tag_array/**` — rebuilt L1D tag
  macros and their generated outputs.
- `rtl/core/c_id_iex.v`, `rtl/core/c_iex_im.v`, `rtl/core/controller.v`,
  `rtl/core/riscv_module.v`, `rtl/core/top_module.v` — `fence.i` is recognised, commits
  like a CSR write, redirects fetch and raises the SoC `fencei` pulse.
- `rtl/soc/riscv_soc.v` — empties the L1I when `fence.i` commits.
- `rtl/mem_ff/l1d_tag_array.v` — flip-flop L1D tag array updated for the new tag width.
- Tests: `sw/test_fencei.S`, `sw/test_matmul.S`, `sim/tb_soc.v`, `sim/tb_l1d.v`,
  `sim/run.sh`, `sim/random_test.py`.
- Docs: `README.md`, `docs/ROADMAP.md`, `docs/core_roadmap_proposal.md`,
  `docs/linux_rust_proposal.md`.

### 2.3 Access faults (TRAP-7, milestone 3)

- New: `rtl/soc/addr_map.v` — the SoC tells the core whether an address is RAM, a device,
  or empty; also flags instruction fetch from inactive memory.
- `rtl/core/controller.v` — load/atomic/store access fault causes 5/7; instruction access
  fault cause 1; new `tvalsel` for PC.
- `rtl/core/if_id.v`, `rtl/core/c_id_iex.v`, `rtl/core/c_iex_im.v`,
  `rtl/core/riscv_module.v`, `rtl/core/riscv_soc.v` — carry and connect the address-map
  information.
- Tests: `sw/test_fault.S`, `sw/test_trap.S`, `sim/tb_soc.v`, `sim/tb_params.v`,
  `sim/compare_trace.py`, `sim/random_test.py`.
- Docs: `README.md`, `docs/ROADMAP.md`, `docs/core_roadmap_proposal.md`.

### 2.4 User mode (PRIV-1, milestone 4)

- `rtl/core/csr.v` — privilege state `priv_m`, `mstatus.MPP`/`MPRV`/`TW`, `mcounteren`,
  CSR permission checks, `mret` to user mode, trap entry saving machine/user mode.
- `rtl/core/controller.v` — user-mode legality (`mret`, `wfi` with TW, CSR access),
  `ecall` cause 8, interrupt handling in user mode.
- `rtl/core/riscv_module.v`, `rtl/core/top_module.v`, `rtl/core/datapath.v`,
  `rtl/core/c_id_iex.v`, `rtl/core/c_iex_im.v` — privilege input/output wiring and
  refetch after a mode change.
- Tests: `sw/test_user.S`, updated `sw/test_irq.S`, `sw/test_trap.S`,
  `sim/compare_trace.py`, `sim/run.sh`, `sim/tb_params.v`.
- Docs: `README.md`, `docs/ROADMAP.md`, `docs/core_roadmap_proposal.md`.

### 2.5 64 MB RAM address map and rebuilt cache tags (MEM-1, MEM-3, milestone 3)

- `cache/configs/l1i.py`, `cache/configs/l1d.py`, `cache/configs/l2.py` — address width
  increased to cover 64 MB; L1I/L1D/L2 tag widths grow by 8 bits.
- `cache/output/l1i/l1i.v`, `cache/output/l1i/l1i_tag_array_config.py`,
  `cache/output/l1i/l1i.log` — regenerated.
- `cache/output/l2/l2.v`, `cache/output/l2/l2_tag_array_config.py`,
  `cache/output/l2/l2.log` — regenerated.
- `cache/output/l1d/l1d.v` and L1D config — regenerated with write-through and new tags.
- `cache/sram/l1i_tag_array/**`, `cache/sram/l1d_tag_array/**`,
  `cache/sram/l2_tag_array/**` — rebuilt OpenRAM tag macros and all generated views
  (`.gds`, `.lef`, `.v`, `.lib`, `.log`, datasheet, build scripts).
- `cache/sram_sky130/l1i_tag_array/**`, `cache/sram_sky130/l1d_tag_array/**`,
  `cache/sram_sky130/l2_tag_array/**` — rebuilt sky130 tag macros.
- `cache/sram_overrides/scn4m_subm/l1d_tag_array.py`,
  `cache/sram_overrides/scn4m_subm/l1i_tag_array.py`,
  `cache/sram_overrides/sky130/l1d_tag_array.py`,
  `cache/sram_overrides/sky130/l1i_tag_array.py` — new tag-array overrides.
- `rtl/mem_ff/l1d_tag_array.v`, `rtl/mem_ff/l1i_tag_array.v`,
  `rtl/mem_ff/l2_tag_array.v` — flip-flop tag arrays match the new widths.
- `rtl/soc/riscv_soc.v`, `rtl/soc/addr_map.v` — 64 MB memory map at `0x8000_0000` with
  devices below it.
- Tests: `sim/tb_soc.v`, `sim/tb_l1d.v`, `sim/run.sh`, `sim/tb_params.v`,
  `sw/test_mem.S`, `sw/test_bytes.S`, `sw/test_atomic.S`, `sw/test_muldiv.S`,
  `sw/test_csr.S`, `sw/test_params.S`, `sw/test_trap.S`, `sw/common.h`, `sw/link.ld`,
  `sw/gen_muldiv.py`.
- Docs: `README.md`, `docs/ROADMAP.md`.

### 2.6 Devices: CLINT, PLIC, UART (SOC-1, SOC-2, SOC-3)

- New: `rtl/soc/clint.v` — CLINT timer/software interrupt.
- New: `rtl/soc/plic.v` — SiFive PLIC-compatible interrupt controller, machine and
  supervisor contexts, UART source and accelerator source slot.
- New: `rtl/soc/uart16550.v` — 16550A-compatible UART.
- New: `rtl/soc/devices.v` — common device bus wrapper for CLINT, PLIC and UART.
- `rtl/soc/addr_map.v` — address decode for RAM/devices/empty.
- `rtl/soc/riscv_soc.v` — connections and MMIO map.
- Tests: `sim/tb_plic.v`, `sim/tb_uart.v`, `sim/tb_soc.v`, `sw/test_devices.S`,
  `sim/run.sh`.
- Docs: `README.md`, `docs/ROADMAP.md`, `docs/core_roadmap_proposal.md`.

### 2.7 Boot ROM and device tree (SOC-4, SOC-5, milestone 4)

- New: `rtl/soc/bootrom.v` — boot ROM at `0x1000`; starts the core, puts the hart ID and
  device-tree address in `a0`/`a1`, jumps to RAM.
- New: `sw/boot/bootrom.S`, `sw/boot/bootrom.ld`,
  `sw/boot/devicetree.py`, `sw/boot/make_bootrom.py`, `sw/boot/soc.dts` — boot code and
  generated device tree.
- `rtl/soc/riscv_soc.v` — ROM wiring and reset PC/start behavior.
- `sw/test_boot.S`, `sim/tb_soc.v`, `sim/run.sh` — boot checks.
- Docs: `README.md`, `docs/ROADMAP.md`.

### 2.8 Dedicated Verilator harness (simulation step 5)

- New: `sim/harness/harness.v`, `sim/harness/main.cpp`, `sim/harness/accel_stub.v`.
- `sim/run.sh` — `harness` mode and loading/console commands.
- Tests/software: `sw/test_boot.S`, `sw/rust/**`, `sw/linux/**`.
- Docs: `README.md`, `docs/ROADMAP.md`.

### 2.9 Software: bare-metal Rust and Linux preparation

- New: `sw/rust/Cargo.toml`, `sw/rust/Cargo.lock`, `sw/rust/build.rs`,
  `sw/rust/link.ld`, `sw/rust/src/main.rs`, `sw/rust/.cargo/config.toml` — bare-metal
  Rust program (console, typed line by interrupt, RAM test).
- New: `sw/linux/README.md`, `sw/linux/build.sh`,
  `sw/linux/buildroot.defconfig`, `sw/linux/linux-nommu.config` — starting point for
  Linux without an MMU; no kernel has been built in this repository yet.
- `sw/Makefile`, `sw/link.ld`, `sw/common.h`, `sw/gen_muldiv.py` — build/test changes.
- Docs: `README.md`, `docs/ROADMAP.md`.

### 2.10 Tests and simulation scripts

New tests:

- `sw/test_irq.S` — interrupts, CLINT registers, `lr.w`/`sc.w` and `amo` across
  interrupts, user-mode interrupt behavior.
- `sw/test_fault.S` — access faults, RAM edges, devices, instruction fetch faults.
- `sw/test_user.S` — user mode, `mcounteren`, `mret`, illegal user accesses.
- `sw/test_devices.S` — UART, PLIC, machine external interrupts.
- `sw/test_boot.S` — boot ROM and device tree.
- `sw/test_fencei.S` — self-modifying code and L1I invalidation.

New simulation support:

- `sim/riscv-tests/timer/riscv_test.h` — timer-interrupt test handler.
- `sim/tb_plic.v`, `sim/tb_uart.v` — device unit tests.
- `sim/harness/*` — dedicated Verilator harness.

Updated tests/helpers:

- `sw/test_trap.S`, `sw/test_atomic.S`, `sw/test_matmul.S`, `sw/test_bytes.S`,
  `sw/test_csr.S`, `sw/test_mem.S`, `sw/test_muldiv.S`, `sw/test_params.S`.
- `sim/run.sh`, `sim/compare_trace.py`, `sim/random_test.py`, `sim/tb_soc.v`,
  `sim/tb_l1d.v`, `sim/tb_params.v`, `sim/riscv-tests/Makefile`,
  `sim/riscv-tests/link.ld`, `sim/riscv-tests/known_failures`,
  `sim/riscv-tests/README.md`.

### 2.11 Documentation

- `docs/ROADMAP.md` — updated to 2026-12-23; milestones 1-3 and core step 4 marked done.
- `docs/core_roadmap_proposal.md` — detailed step 3/4 results and device/harness notes.
- `docs/linux_rust_proposal.md` — related notes.
- `README.md` — feature, verification and memory-map updates.
- `docs/traps_atomics_timer_explained.md` — design explanation written at the previous
  checkpoint; it explains the earlier trap/atomic design, while its timer section is now
  historical because interrupts were added in `2b975a1`.
- `.gitignore` — build/generated output entries.

---

## 3. Complete changed-file list (`9f3bf8f..2b975a1`)

```text
M  cache/configs/l1d.py
M  cache/configs/l1i.py
M  cache/configs/l2.py
M  cache/output/l1d/l1d.log
M  cache/output/l1d/l1d_tag_array_config.py
M  cache/output/l1d/l1d.v
M  cache/output/l1i/l1i.log
M  cache/output/l1i/l1i_tag_array_config.py
M  cache/output/l1i/l1i.v
M  cache/output/l2/l2.log
M  cache/output/l2/l2_tag_array_config.py
M  cache/output/l2/l2.v
M  cache/sram/l1d_tag_array.py
M  cache/sram/l1d_tag_array/datasheet.info
M  cache/sram/l1d_tag_array/l1d_tag_array.gds
M  cache/sram/l1d_tag_array/l1d_tag_array.html
M  cache/sram/l1d_tag_array/l1d_tag_array.lef
M  cache/sram/l1d_tag_array/l1d_tag_array.log
M  cache/sram/l1d_tag_array/l1d_tag_array.py
M  cache/sram/l1d_tag_array/l1d_tag_array.v
M  cache/sram/l1d_tag_array/l1d_tag_array_TT_5p0V_25C.lib
M  cache/sram/l1i_tag_array.py
M  cache/sram/l1i_tag_array/datasheet.info
M  cache/sram/l1i_tag_array/l1i_tag_array.gds
M  cache/sram/l1i_tag_array/l1i_tag_array.html
M  cache/sram/l1i_tag_array/l1i_tag_array.lef
M  cache/sram/l1i_tag_array/l1i_tag_array.log
M  cache/sram/l1i_tag_array/l1i_tag_array.py
M  cache/sram/l1i_tag_array/l1i_tag_array.v
M  cache/sram/l1i_tag_array/l1i_tag_array_TT_5p0V_25C.lib
M  cache/sram/l2_tag_array.py
M  cache/sram/l2_tag_array/datasheet.info
M  cache/sram/l2_tag_array/l2_tag_array.gds
M  cache/sram/l2_tag_array/l2_tag_array.html
M  cache/sram/l2_tag_array/l2_tag_array.lef
M  cache/sram/l2_tag_array/l2_tag_array.log
M  cache/sram/l2_tag_array/l2_tag_array.py
M  cache/sram/l2_tag_array/l2_tag_array.v
M  cache/sram/l2_tag_array/l2_tag_array_TT_5p0V_25C.lib
A  cache/sram_overrides/scn4m_subm/l1d_tag_array.py
A  cache/sram_overrides/scn4m_subm/l1i_tag_array.py
A  cache/sram_overrides/sky130/l1d_tag_array.py
A  cache/sram_overrides/sky130/l1i_tag_array.py
M  cache/sram_sky130/build_summary.log
M  cache/sram_sky130/l1d_tag_array.py
M  cache/sram_sky130/l1d_tag_array/datasheet.info
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.gds
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.html
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.lef
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.log
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.py
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array.v
M  cache/sram_sky130/l1d_tag_array/l1d_tag_array_TT_1p8V_25C.lib
M  cache/sram_sky130/l1i_tag_array.py
M  cache/sram_sky130/l1i_tag_array/datasheet.info
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.gds
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.html
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.lef
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.log
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.py
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array.v
M  cache/sram_sky130/l1i_tag_array/l1i_tag_array_TT_1p8V_25C.lib
M  cache/sram_sky130/l2_tag_array.py
M  cache/sram_sky130/l2_tag_array/datasheet.info
M  cache/sram_sky130/l2_tag_array/l2_tag_array.gds
M  cache/sram_sky130/l2_tag_array/l2_tag_array.html
M  cache/sram_sky130/l2_tag_array/l2_tag_array.lef
M  cache/sram_sky130/l2_tag_array/l2_tag_array.log
M  cache/sram_sky130/l2_tag_array/l2_tag_array.py
M  cache/sram_sky130/l2_tag_array/l2_tag_array.v
M  cache/sram_sky130/l2_tag_array/l2_tag_array_TT_1p8V_25C.lib
M  docs/core_roadmap_proposal.md
M  docs/linux_rust_proposal.md
M  docs/ROADMAP.md
A  docs/traps_atomics_timer_explained.md
M  README.md
M  .gitignore
M  rtl/core/c_id_iex.v
M  rtl/core/c_iex_im.v
M  rtl/core/controller.v
M  rtl/core/csr.v
M  rtl/core/datapath.v
M  rtl/core/if_id.v
M  rtl/core/riscv_module.v
M  rtl/core/top_module.v
M  rtl/core/trace.v
M  rtl/mem_ff/l1d_tag_array.v
M  rtl/mem_ff/l1i_tag_array.v
M  rtl/mem_ff/l2_tag_array.v
A  rtl/soc/addr_map.v
A  rtl/soc/bootrom.v
A  rtl/soc/clint.v
A  rtl/soc/devices.v
A  rtl/soc/plic.v
M  rtl/soc/riscv_soc.v
A  rtl/soc/uart16550.v
M  sim/compare_trace.py
A  sim/harness/accel_stub.v
A  sim/harness/harness.v
A  sim/harness/main.cpp
M  sim/random_test.py
M  sim/riscv-tests/known_failures
M  sim/riscv-tests/link.ld
M  sim/riscv-tests/Makefile
M  sim/riscv-tests/README.md
A  sim/riscv-tests/timer/riscv_test.h
M  sim/run.sh
M  sim/tb_l1d.v
M  sim/tb_params.v
A  sim/tb_plic.v
M  sim/tb_soc.v
A  sim/tb_uart.v
A  sw/boot/bootrom.ld
A  sw/boot/bootrom.S
A  sw/boot/devicetree.py
A  sw/boot/make_bootrom.py
A  sw/boot/soc.dts
M  sw/common.h
M  sw/gen_muldiv.py
M  sw/link.ld
A  sw/linux/buildroot.defconfig
A  sw/linux/build.sh
A  sw/linux/linux-nommu.config
A  sw/linux/README.md
M  sw/Makefile
A  sw/rust/build.rs
A  sw/rust/.cargo/config.toml
A  sw/rust/Cargo.lock
A  sw/rust/Cargo.toml
A  sw/rust/link.ld
A  sw/rust/src/main.rs
M  sw/test_atomic.S
A  sw/test_boot.S
M  sw/test_bytes.S
M  sw/test_csr.S
A  sw/test_devices.S
A  sw/test_fault.S
A  sw/test_fencei.S
A  sw/test_irq.S
M  sw/test_matmul.S
M  sw/test_mem.S
M  sw/test_muldiv.S
M  sw/test_params.S
M  sw/test_trap.S
A  sw/test_user.S
```

To regenerate the list:

```bash
git diff --name-status 9f3bf8f..2b975a1
git diff --stat 9f3bf8f..2b975a1
```

To see the per-commit change:

```bash
git show --stat a965680
git show --stat 2b975a1
```

---

## 4. What is not yet implemented

- Supervisor mode and Sv32 address translation (core step 5, milestone 5).
- `time`/`timeh` CSR; `misa` and the remaining OpenSBI expectations (step 6).
- Linux without an MMU built and booted (software step 3).
- OpenSBI/full Linux/BusyBox, Rust driver, out-of-order core.
- Memory steps 4-7 and devices step 5 (accelerator interrupt and coherent DMA).
- Chip tag/OpenLane run.
