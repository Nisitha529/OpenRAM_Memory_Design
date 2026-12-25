# Milestone 6: Full Linux

**Written:** 2026-12-25
**Part of:** [ROADMAP.md](ROADMAP.md) (core step 6, memory step 5, software)
**Requirements:** PRIV-5, PRIV-6, MEM-4 (recommended), the software list of the requirements document (section 5)

**Finished when:** OpenSBI and Linux with virtual memory reach a shell ten times in a row (`sim/run.sh linux-mmu 10`).

**Status (2026-12-25): finished.** `sim/run.sh linux-mmu 10` boots OpenSBI and Linux with virtual memory to a shell
ten times in a row, each boot with its own random memory timing (4 to 7 cycles per line), so that interrupts land at
other instructions: 876 to 880 million cycles per boot.

---

## 1. What runs

| Stage | Where | Mode | What it is |
|---|---|---|---|
| Boot ROM | `0x0000_1000` | Machine | As in milestone 4: hart ID in `a0`, the device tree in `a1`, jump to `0x8000_0000` |
| OpenSBI 1.6 | `0x8000_0000` | Machine | The generic platform, `fw_jump`. It finds the CLINT, PLIC and UART in the device tree, moves the tree to `0x8220_0000`, emulates what the core lacks (misaligned accesses) and starts the kernel |
| Linux 6.18.7 | `0x8040_0000` | Supervisor | With Sv32 virtual memory; the timer through SBI calls to OpenSBI, interrupts from the PLIC's supervisor context, the console on the 16550 |
| BusyBox | RAM disk in the kernel | User | Built with uClibc-ng, as in milestone 4 |

Everything is built by Buildroot (`sw/linux/build.sh mmu`, into `/data/buildroot/output-mmu`), from the same
downloads as milestone 4. The harness loads `fw_jump.bin` and `Image`; `sim/run.sh linux-mmu [n]` boots, logs in,
runs a few commands, and repeats that `n` times.

---

## 2. What the hardware needed

| Item | Decision |
|---|---|
| `misa` (PRIV-5) | Already right since milestone 5: `0x40141101`, with S and U |
| `time`, `timeh` (PRIV-6) | They read the CLINT's `mtime` now, through a 64-bit input of the core (supervisor build only, so the core without S stays the proven one). Trapping would also be allowed (OpenSBI then emulates them), but Linux reads the time often, and a trap to OpenSBI costs about a hundred cycles each time. Lower modes need the TM bit of `mcounteren` (and `scounteren` for user mode), as for the other counters |
| Device tree | `mmu-type` is `riscv,sv32` now, and the ISA string names `zicntr`. The kernel without virtual memory of milestone 4 does not use the MMU, so one tree serves both |
| Larger caches (MEM-4, recommended) | Not yet. Linux is slow with 512-byte L1 caches, not broken. First a boot that works; then the cache sizes, if the boot time asks for it |

**Found by the first boots**

| Problem | Where it showed | Fix |
|---|---|---|
| OpenSBI touches `mstatush` (the upper half of `mstatus` on RV32, privileged spec 1.12) in its start-up code and in every trap, without probing for it. The core trapped, and OpenSBI stopped before printing anything | OpenSBI hung at its first instructions | `mstatush` exists now (supervisor build): it reads 0 and ignores writes, as Spike does |
| `mip.SEIP` reads as the software bit OR the PLIC's signal. A `csrs` or `csrc` on `mip` (OpenSBI does them to pass the timer to Linux) copied the PLIC's signal into the software bit when it came at that moment, and the bit then stayed 1: a supervisor external interrupt every 1,600 cycles for ever | The kernel reached user space, then did nothing but take interrupts (the harness's new `--sample` and `--traps` options showed it) | `csrrs` and `csrrc` now modify the software bit alone, as the specification says; `test_devices` does such a write while the PLIC asserts and fails without the fix |

The dedicated Verilator program got two options for this: `--sample N` prints the PC and mode every N cycles, and
`--traps C` prints every trap after cycle C.

---

## 3. Checks

| Check | What it shows |
|---|---|
| `test_irq` | `time` and `timeh` follow the CLINT's `mtime` |
| `test_boot`, `sim/run.sh params` | The boot ROM with the new device tree |
| `sim/run.sh linux` | The kernel of milestone 4 still boots with the new tree |
| `sim/run.sh linux-mmu 10` | The goal |
| Proof | With `EN_S = 0` the core is still the milestone-4 core |

---

## 4. Risks

| Risk | What we do about it |
|---|---|
| OpenSBI expects something the core does not have | It probes optional CSRs by trapping (the core traps on every CSR it lacks, TRAP-2); misaligned accesses trap and OpenSBI emulates them |
| A boot takes too long in simulation | Measure first; larger caches (memory step 5) cut the misses; the harness runs at about 1.2 million cycles per second |
| A rare fault in the paging hardware that the tests missed | Spike compares every instruction of the tests; Linux itself is the big test. A failure gets a trace from the harness, compared with what the kernel expects |

---

## 5. Results

| Check | Result |
|---|---|
| Latency sweep | Nine boots with the memory at 4, 5, ... 12 cycles per line: all reached the shell, in 0.72 to 4.7 billion cycles. At 13 the timer ticks take nearly all the time (the device tree says 10 MHz, and each tick costs more than the CPU can spare), so that boot was stopped; it says nothing about correctness |
| `sim/run.sh linux-mmu 10` | Ten boots to a shell in a row, each with its own random memory timing (4 to 7 cycles per line): 876 to 880 million cycles per boot, each with a different number of timer interrupts (20,570 to 20,703). `uname`, `/proc/cpuinfo` (`mmu: sv32`), `/proc/interrupts` (timer through OpenSBI, UART through the PLIC's supervisor context) all answer; the logs show no warning, oops or fault |
| The same boot on perfect memory (testbench) | Reaches the login prompt too; the kernel starts `/init` after 100 million cycles instead of 340 million |
| Where the time goes | 215 million instructions per boot at latency 4, 3.2 cycles each; 57 % of the cycles wait for a cache. At latency 12 and 13 the timer interrupts take a large share of what is left, because the device tree says 10 MHz: see [larger_caches_proposal.md](larger_caches_proposal.md) |
| Linux without virtual memory (milestone 4) | Still boots with the new device tree |
| Random programs | 1,200 programs, a third of them under virtual memory in supervisor mode, half with the timer: all the same as Spike (interrupts now also land during page-table walks) |
| Planted bugs | 7 of 7 for this milestone (the `mip` read-modify-write, `mstatush`, `time`); the one that first got past (`time` reading the cycle counter) led to a stronger check in `test_irq` |
| Proof | With `EN_S = 0` the core is still the milestone-4 core |
| Full regression | 31 of 31 parts |
