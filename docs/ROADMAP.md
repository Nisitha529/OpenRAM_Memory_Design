# Project Roadmap

**Updated:** 2027-01-02

This page shows where the project is going and the path for each part of it. The linked documents hold the details.

The requirement IDs (such as ISA-1 or MEM-2) and milestones 1 to 10 come from `riscv_core_requirements.md`, which is
kept outside this repository in `MOODLE/Linux_kernel_development/`.

---

## 1. Where we are going

**A RISC-V computer we built ourselves, running Linux, with our own matrix accelerator behind our own Rust driver.**

| Goal | Reached when |
|---|---|
| **G1. Boot Linux** | 32-bit Linux with virtual memory reaches a shell on every boot |
| **G2. Use the accelerator from Linux** | A Linux program multiplies matrices through a Rust driver, and the results match software |
| **G3. Go out-of-order** | Every milestone still passes, and each finished instruction matches the in-order core |

Two side goals run next to these and never hold them up:

- **Chip:** today's 32-bit SoC passes every layout check in sky130.
- **Accelerator:** fp16 data, lower power, then matrices up to 4096 × 4096.

---

## 2. The map: every milestone, every domain

Work down the table. A milestone is finished only when its last column is true. A dash means nothing to do there.

| Milestone | Core | Memory | Devices | Accelerator | Software and tests | Finished when |
|---|---|---|---|---|---|---|
| **1. Traps** | Two small fixes, traps, control registers | – | Trace port | – | Official test suite in `sim/` | `rv32mi` passes |
| **2. Atomics and timer** | Atomics, interrupts, `fence.i` | Write-through L1D, a way to empty L1I | Timer | – | Timer-interrupt test setup | `rv32ua` and `fence_i` pass through the real caches, and the suites pass while a timer interrupts |
| **3. SoC** | Faults for empty addresses | 64 MB of RAM at the QEMU address | Console, interrupt controller | – | Bare-metal Rust program | It prints, receives typed characters by interrupt, and passes a test of all the RAM |
| **4. First Linux** | User mode | – | Boot code, device tree | – | Kernel without virtual memory | It reaches a shell |
| **5. Virtual memory** | Supervisor mode, Sv32 | Address translation in front of the caches | – | – | – | `rv32si` and the virtual-memory test versions pass |
| **6. Full Linux (G1)** | Last registers OpenSBI needs | Larger caches | – | – | OpenSBI, Linux, BusyBox | It reaches a shell ten times in a row |
| **7. Rust in the kernel** | – | – | – | – | Patched 32-bit kernel (run on the SoC instead of QEMU) | It loads a Rust module (**done**, 2026-12-25) |
| **8. Rust driver, polling (G2)** | – | – | – | Version register, size check (both optional) | The driver | Results are right for every size from 1 to 16 (**done**, 2027-01-01) |
| **9. Interrupts and DMA** | – | Coherent DMA (**done**, 2026-12-30) | Accelerator interrupt (**done**, 2026-12-30) | Interrupt control; 32-bit addresses (**done**, 2026-12-30) | DMA in the driver | The same test passes with DMA while other programs run (**done**, 2027-01-02) |
| **10. Out-of-order (G3)** | Out-of-order engine | Caches that keep working during a miss | – | – | In-order core as the reference | Milestones 1 to 9 pass again and every instruction matches |

**What can run side by side:**

```
chip         layout run of today's SoC (any time, on its own)

hardware     1 ─► 2 ─► 3 ─► 4 ─► 5 ─► 6 ─┐
                                         ├─► 8 ─► 9 ─► 10
software     7 (in QEMU, can start now) ─┘

accelerator  fp16 and low power, on their own branch ─► join after 8 ─► large matrices after 9
```

---

## 3. The path for each domain

### 3.1 Core

Details: [core_roadmap_proposal.md](core_roadmap_proposal.md)

**Today:** RV32IMA, five stages, in order. Byte accesses, multiply and divide, the counters, machine-mode traps,
atomics, `fence.i`, interrupts, access faults, user and supervisor mode and Sv32 virtual memory are done. On the real
caches it passes 42 of 43 official `rv32ui` tests, all 8 `rv32um` tests, all 10 `rv32ua` tests, 14 of 16 `rv32mi` tests
and the supervisor suite `rv32si`, and the first three suites pass just the same while a timer interrupts every few
hundred cycles.

| Step | Build | Requirements | Milestone | Status |
|---|---|---|---|---|
| 1 | Two small fixes: `jalr` clears bit 0 of its target; a running divide can be cancelled | ISA-1, TRAP-5 | 1 | **Done** (2026-12-16). Traps drive the cancel since step 2. |
| 2 | Traps, the machine-mode registers, and `ecall`, `ebreak`, `mret`, `wfi` | ISA-2, ISA-3, TRAP-1 to 4, PRIV-3 | 1 | **Done** (2026-12-18). `rv32mi` passes except the two tests of optional features. |
| 3 | Atomics, interrupts, `fence.i` | ISA-4, ISA-5, TRAP-6 | 2 | **Done**: atomics (2026-12-21), `fence.i` (2026-12-22), interrupts (2026-12-23). `rv32ua` and `fence_i` pass on the real caches, and `rv32ui`, `rv32um` and `rv32ua` pass while a timer interrupts. |
| 4 | Access faults and user mode | TRAP-7, PRIV-1 | 3, 4 | **Done** (2026-12-23). Access faults: `test_fault` matches Spike, and the core is proven unchanged when everything is memory. User mode: `test_user` matches Spike (`--priv=mu`), and the official suites still pass. |
| 5 | Supervisor mode and Sv32 virtual memory | ISA-7, PRIV-2 to 4, VM-1 to 9 | 5 | **Done** (2026-12-25): `rv32si` and the virtual-memory versions of `rv32ui/um/ua` pass, the same as Spike; plan and results in [milestone5_supervisor_vm.md](milestone5_supervisor_vm.md) |
| 6 | `misa` and `time` as OpenSBI expects them | PRIV-5, PRIV-6 | 6 | **Done** (2026-12-25): `time` and `timeh` read the CLINT's `mtime`; also `mstatush`, and a fix to how `csrs`/`csrc` treat `mip.SEIP` ([milestone6_full_linux.md](milestone6_full_linux.md)) |
| 7 | Out-of-order | OOO-1 to 6 | 10 | Designed (2027-01-01), building has only started: [milestone10_out_of_order.md](milestone10_out_of_order.md) |

### 3.2 Memory and caches

Details: [linux_rust_proposal.md](linux_rust_proposal.md), section 3

**Today:** 64 MB of RAM at `0x8000_0000`, two 512-byte L1 caches and a 2 KB L2. Below the RAM sit the devices,
uncached; everything else is empty and faults. The L1D is write-through, and since 2026-12-30 it
drops every line the accelerator's DMA writes, so software never has to empty it.

| Step | Build | Requirements | Milestone | Status |
|---|---|---|---|---|
| 1 | Make the L1D write-through, and stop the SoC from re-sending a store that is already finished | basis for steps 2, 4 and 6 | 2 | **Done** (2026-12-22) |
| 2 | Empty the L1I for `fence.i`, with a pulse on its reset | ISA-5 | 2 | **Done** (2026-12-22) |
| 3 | 64 MB of RAM at `0x8000_0000`. Everything below it is an uncached device or a fault. | MEM-1, MEM-3, TRAP-7 | 3 | **Done** (2026-12-23). The caches' tags grew by 8 bits; the OpenRAM tag macros were rebuilt (0.35 µm: DRC 0, LVS match). The testbench models 256 KB by default and all 64 MB on request. |
| 4 | Translate addresses before the caches. The page-table walker reads through the L1D (write-through, so it sees every store) | VM-6, VM-7, VM-9 | 5 | **Done** (2026-12-25), with milestone 5 |
| 5 | Larger caches: 4 KB for each L1 and 64 KB for the L2 | MEM-4 | 6 | Proposed for simulation only ([larger_caches_proposal.md](larger_caches_proposal.md)): Linux waits for a cache in 57 % of its cycles |
| 6 | Coherent DMA: the L1D drops every line the accelerator's DMA writes (tag compare), with an ownership rule for software; this replaced "empty the L1D when a job ends". `fence` (ISA-6) has nothing to wait for: a store finishes only once the L2 has it | MEM-2, ISA-6 | 9, done early for 8 | **Done** (2026-12-30): [accelerator_coherent_dma_proposal.md](accelerator_coherent_dma_proposal.md), `sw/test_dma.S`; CPU cycle counts unchanged |
| 7 | A handshake on each cache port, and an L1D that keeps working during a miss | OOO-6 | 10 | To do |

Steps 1 and 2 are built. The other experiments ran on 2026-12-16 in a scratch copy and are not in the repository yet.

### 3.3 Devices and boot

**Today:** QEMU's address map with a timer compatible with SiFive's CLINT, an interrupt controller compatible with its
PLIC, a 16550 console (UART), the accelerator with its interrupt, one control register block, and a boot ROM with the
device tree.

| Step | Build | Requirements | Milestone |
|---|---|---|---|
| 1 | Trace port: report every finished instruction | SOC-6 | 1 (**done**, 2026-12-20) |
| 2 | Timer compatible with SiFive's CLINT | SOC-1 | 2 (**done**, 2026-12-23) |
| 3 | QEMU's address map, a 16550 console, and an interrupt controller compatible with SiFive's PLIC | SOC-2, SOC-3 | 3 (**done**, 2026-12-23) |
| 4 | Configurable reset address (**done**: the `RESET_PC` parameter, 2026-12-19), boot code, device tree | SOC-4, SOC-5 | 4 (**done**, 2026-12-23: a boot ROM at `0x1000` with the device tree inside, `test_boot`) |
| 5 | Connect the accelerator's interrupt | ACC-1 | 9 (**done**, 2026-12-30: source 2 of the PLIC) |

In simulation the boot code can simply be loaded into RAM. A real boot ROM is only needed on a board.

### 3.4 Accelerator

Details: [fp16_accelerator_design.md](fp16_accelerator_design.md), [low_power_proposal.md](low_power_proposal.md),
[scaling_4096_proposal.md](scaling_4096_proposal.md)

**Today:** an 8 × 8 array for 16-bit integers, up to 16 × 16 matrices. It works from bare-metal programs and, through
its Rust driver, from Linux programs, with coherent DMA, an interrupt, a stop bit and a version register.

| Step | Build | Requirements | When |
|---|---|---|---|
| 1 | Nothing is required for the first driver. Worth adding: a version register, and an error for sizes it cannot handle | ACC-4, ACC-6 | Milestone 8 (**done**, 2026-12-30) |
| 2 | An interrupt that software can enable and clear, full 32-bit DMA addresses (with a guard and an error bit for addresses outside RAM), a stop bit | ACC-1, ACC-2, ACC-3, ACC-5 | Milestone 9 (**done**, 2026-12-30) |
| 3 | fp16 inputs and fp32 results, with clock gating and zero skipping built in the same change | – | Own branch; merge after 8 |
| 4 | Any size up to 4096: hardware loops, row pitches, a faster path to memory | – | After 9 |
| 5 | Data reuse in on-chip SRAM, a faster clock or a bigger array | – | After working SRAM |

**What Linux changes in these plans:**

- **Keep 16-bit integers for the first driver.** Integer results are exact, so any mismatch is a real bug. The version
  register later tells the driver which accelerator it has.
- **The direct memory path conflicts with Linux as planned.** The scaling plan sends DMA past the L2, but the L2 can
  still hold data the CPU has just written. That path must check the L2 first, or use a memory area the CPU never
  caches. Decide this before step 4.
- **Large matrices need more RAM.** A 4096 × 4096 job has 128 MB of data. 64 MB is enough for Linux, not for both.

### 3.5 Software

Details: the requirements document, section 5

**Today:** bare-metal assembly tests, a bare-metal Rust program that runs on the SoC (`sw/rust/`: console, a typed
line by interrupt, a test of the whole RAM), a kernel with Rust on the SoC (milestone 7), and the accelerator's Rust
driver in it, with a test program for every matrix size.

| Step | Build | Milestone | Needs |
|---|---|---|---|
| 1 | The patched 32-bit kernel with Rust | 7 | **Done** (2026-12-25), on the SoC instead of QEMU: `sw/linux/build_rust.sh`, `sim/run.sh linux-rust` loads the Rust samples with `insmod` ([milestone7_rust_kernel.md](milestone7_rust_kernel.md)) |
| 2 | A bare-metal Rust program: console, typed input, RAM test | 3 | **Done** (2026-12-23): `sim/run.sh rust full` |
| 3 | Linux without virtual memory | 4 | **Done** (2026-12-24): `sw/linux/` (Buildroot, Linux 6.18.7, BusyBox), `sim/run.sh linux` reaches a shell |
| 4 | OpenSBI, full Linux and BusyBox | 6 | **Done** (2026-12-25): `sw/linux/build.sh mmu`, `sim/run.sh linux-mmu 10` reaches a shell ten times in a row |
| 5 | The Rust driver, polling | 8 | **Done** (2027-01-01): `sw/linux/matmul/`, `sim/run.sh linux-matmul` ([milestone8_rust_driver.md](milestone8_rust_driver.md)) |
| 6 | The Rust driver with interrupts and DMA | 9 | **Done** (2027-01-02): the same driver, `sim/run.sh linux-matmul busy` |

**Fallback:** Linux does not officially support Rust on 32-bit RISC-V. If the patch causes trouble, the Rust register
code can be linked into a small C driver.

### 3.6 Simulation and checking

**Today:** `sim/run.sh` runs the same testbench in two simulators. Icarus shows anything that was never reset.
Verilator is over 100 times faster. `sim/run.sh official` runs the official tests five ways: perfect memory, random
stalls, the real caches, and the last two again with a timer interrupt.

| Step | Build | Milestone | Status |
|---|---|---|---|
| 1 | Verilator in `sim/run.sh` | – | **Done** (2026-12-16) |
| 2 | The official RISC-V tests in `sim/` | 1 | **Done** (2026-12-16). The machine-mode suite `rv32mi` joined with traps (2026-12-18). |
| 3 | Compare every finished instruction with the Spike simulator, through the trace port | 1 onwards | **Done** for milestones 1 and 2: `sim/run.sh spike`, and `sim/run.sh random` for random programs (2026-12-20). With interrupts (2026-12-23), Spike takes none: the comparison checks that each one came between two instructions and skips the core's handler. |
| 4 | A timer interrupt every few hundred cycles during the tests, plus random stalls | 2 | **Done** (2026-12-23): the official suites with a timer interrupt every 150 to 405 cycles, and half of the random programs every 200 to 711 |
| 5 | A dedicated Verilator program with a console and a memory loader, for booting Linux | 3, 4 | **Done** (2026-12-23): `sim/harness/`, `sim/run.sh harness`. 1.95 million cycles per second with an empty stand-in for the accelerator (1.1 million with the real one, `ACCEL=1`); 1.24 million since the TLBs (milestone 5). |
| 6 | Compare the out-of-order core with the in-order core | 10 | To do |

| Simulation | Clock cycles per second |
|---|---|
| Whole SoC in Icarus | 16,400 |
| Whole SoC in Verilator, with today's testbench | about 1.25 million |
| Whole SoC in Verilator, with the dedicated program (step 5) | 1.24 million, measured since milestone 5 (1.95 million before the TLBs; without the accelerator) |

At these speeds a Linux boot should take minutes.

### 3.7 Chip and FPGA

**Today:** the SoC from November passed DRC, LVS and timing in sky130, with 49 antenna violations. A later run fixed
those, but stopped before its DRC and LVS checks. The byte accesses, multiply/divide and counters came after both runs.

| Step | Build | When |
|---|---|---|
| 1 | Tag the last version before milestone 3 (256 KB at address 0, the chip's address map), and copy the antenna fix from `/data` into `asic/riscv_soc_hier/` | Now |
| 2 | One OpenLane run of the SoC (about 7 hours). It checks the new core features and the antenna fix together. | Any night |
| 3 | A thin board layer for the DE2-115 or a Xilinx board | Optional, after 6 |
| 4 | SRAM macros, probably in FreePDK45, for large caches and accelerator buffers | Before accelerator step 5 |

**The chip and Linux are separate tracks.** The chip keeps its small flip-flop caches and is finished at the tag. The
larger caches and 64 MB of RAM are for simulation and FPGA only. Since milestone 3 the main line has the Linux address
map (RAM at `0x8000_0000`, the UART and the PLIC), so the chip must be built from the tag.

---

## 4. Decisions

**Made:**

| Decision | Why |
|---|---|
| Stay 32-bit | The requirements choose it. The core does not have to be rebuilt for 64-bit; the price is a kernel patch we maintain ourselves. This replaces the earlier advice to go 64-bit. |
| Write-through L1D | Tested: no slowdown, and it solves the sharing problems of `fence.i`, the page-table walker and DMA together |
| Verilator first, FPGA optional | At the measured speed, a Linux boot should take minutes |
| QEMU's address map | The same software runs in QEMU and on our SoC |
| No "run accelerator" instruction | It would freeze the core, and with it the timer interrupt that Linux depends on |
| No floating point in the core | The kernel and programs are built without it |
| Out-of-order comes after milestone 8 | The finished in-order core is the reference to compare against |
| Coherent DMA through an ownership rule and line drops (2026-12-27) | The DMA keeps its full speed and the CPU keeps its small L1D to itself; no flush or invalidate in software. Chosen over letting the accelerator share the L1D ([accelerator_coherent_dma_proposal.md](accelerator_coherent_dma_proposal.md)) |

**Open:**

| Question | Decide before | Suggestion |
|---|---|---|
| How does the accelerator's direct memory path stay coherent? | Accelerator step 4 | The L1D side is solved (coherent DMA at the L2, 2026-12-30). A path that goes past the L2 would still have to check the L2 first, or use a memory area the CPU never caches |
| Which FPGA board, if any? | Chip step 3 | Either vendor works; see [linux_rust_proposal.md](linux_rust_proposal.md) |
| Where does large on-chip SRAM come from? | Accelerator step 5 | FreePDK45, because the sky130 OpenRAM macros had DRC and LVS errors |

---

## 5. Start here

Milestones 1 to 9 are finished (2027-01-02). Linux with virtual memory boots on the SoC to a shell (goal G1), and Linux
programs multiply matrices on the accelerator through its Rust driver, by DMA and with interrupts, while other programs
run (goal G2). These jobs do not depend on each other:

1. **Core:** milestone 10, the out-of-order core (core step 7), with the in-order core as the reference.
2. **Memory:** larger caches for simulation ([larger_caches_proposal.md](larger_caches_proposal.md)), waiting for a
   decision.
3. **Chip:** tag the last version before milestone 3 and start the OpenLane run one night.

---

## 6. Risks

| Risk | What we do about it |
|---|---|
| Rust on 32-bit RISC-V is not supported upstream | Do milestone 7 early; the C driver is the fallback |
| A fault that fails to stop a younger store corrupts memory silently | The trap rules (core roadmap, section 4) are built, `test_trap` checks this case on the real caches, and every instruction is compared with Spike. Since interrupts, the testbench also counts the writes that reach the L2 against the stores that committed. |
| Traps, virtual memory and out-of-order get mixed up | Follow the milestone order, and finish each one before starting the next |
| The accelerator plans drift away from what Linux needs | Accelerator steps 3 and 4 merge only after milestones 8 and 9 |

---

## 7. Which document holds what

| Document | What it covers |
|---|---|
| **This page** | Goals, order and decisions for the whole project |
| `riscv_core_requirements.md` (outside this repository) | Every hardware requirement for Linux, the address map, the device tree and the kernel patch |
| `linux_kernel_learning_guide.md` (next to it) | The study plan for the Linux kernel |
| [core_roadmap_proposal.md](core_roadmap_proposal.md) | How the core gets there, and the out-of-order plan |
| [milestone8_rust_driver.md](milestone8_rust_driver.md) | The accelerator's Linux driver: how it works, its tests and their results |
| [milestone10_out_of_order.md](milestone10_out_of_order.md) | The plan for the out-of-order core |
| [linux_rust_proposal.md](linux_rust_proposal.md) | 32-bit or 64-bit, simulator or FPGA, and the cache experiments |
| [fp16_accelerator_design.md](fp16_accelerator_design.md) | The fp16 accelerator |
| [low_power_proposal.md](low_power_proposal.md) | Power savings for the accelerator |
| [scaling_4096_proposal.md](scaling_4096_proposal.md) | Matrices up to 4096 × 4096 |
