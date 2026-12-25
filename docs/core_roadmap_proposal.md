# RISC-V Core Roadmap

**Updated:** 2026-12-23
**Part of:** [ROADMAP.md](ROADMAP.md), which shows how the core fits with the other domains
**Requirement IDs** (such as TRAP-1) come from `riscv_core_requirements.md`, kept in `MOODLE/Linux_kernel_development/`

---

## 1. Direction

The core used to have one job: start the matmul accelerator and wait. Now it has to run Linux.

- It stays **32-bit** and **in order**, and gains what Linux needs: traps, atomics, interrupts, user and supervisor
  modes, and virtual memory.
- **Out-of-order** comes last, once Linux and the accelerator driver work. The finished in-order core is then the
  reference to compare against.

---

## 2. Where the core is today

| Area | Today | Linux needs |
|---|---|---|
| Instructions | RV32IMA and `fence.i`, with byte and half-word accesses | The supervisor-mode instructions |
| Control registers | The machine-mode set, the counters and the core ID | The supervisor and user sets as well |
| Traps | Precise, in machine mode, with access faults for empty addresses | Delegation to supervisor mode |
| Interrupts | Timer, software and external, in machine mode | Delegation to supervisor mode |
| Privilege | Machine and user | Machine, supervisor and user |
| Virtual memory | None | Sv32 |
| Official tests, real caches | 42 of 43 `rv32ui`, 8 of 8 `rv32um`, 10 of 10 `rv32ua`, 14 of 16 `rv32mi`; the first three also while a timer interrupts | All except `ma_data`, `breakpoint` and `pmpaddr`, plus `rv32si` |

---

## 3. The path to Linux

### Step 1: two small fixes (milestone 1): done

- **`jalr`** kept bit 0 of its target address. It now clears it (ISA-1). `sw/test_core.S` jumps to odd addresses and
  checks the PC.
- **The divider** could not be stopped once it had started: after a divide dropped halfway, the next one got the old
  answer (TRAP-5). It now has a cancel input, tested by `sim/run.sh divider` with thousands of dropped divides.
- Since step 2, a trap, `mret` or CSR write drives the cancel input.

### Step 2: traps (milestone 1): done

- **What:** the core stops at a faulty instruction, records the cause, the PC and the address, and jumps to a handler.
  `mret` returns from it.
- **Where:**
  - a new trap unit;
  - `csr.v` grows from read-only counters into a full register file;
  - the decoder learns `ecall`, `ebreak`, `mret` and `wfi`, and reports unknown instructions;
  - loads and stores check their alignment.
- **Also useful now:** a trace port that reports each finished instruction (SOC-6). It allows a comparison with the Spike
  simulator from the start.
- **Requirements:** ISA-2, ISA-3, TRAP-1 to TRAP-4, PRIV-3.

**Done when:** `rv32mi` passes, except `breakpoint` and `pmpaddr`, which test optional features.

**Result (2026-12-18):** done. `rv32mi` passes 14 of 16 in all three modes (perfect memory, random stalls, real caches);
the two failures are `breakpoint` and `pmpaddr`, as planned.

- The six rules in section 4 are built as written. There is no separate trap unit: the checks sit in the controller's
  execute stage, and the commit logic in its memory stage.
- `sw/test_trap.S` checks every cause, `mepc` and `mtval`, and rules 2, 3, 5 and 6 directly. Rule 4 is about
  interrupts, so its test comes with step 3. The official tests now use
  their own start-up code, which relies on traps.
- Planted bugs: 13 deliberate mistakes in the trap logic. 11 were caught by the tests (the two store mistakes only
  show on the real caches, where the request leaves execute). The other 2 cannot be seen today: they remove the cancel
  from the divider and the multiplier, and the pipeline already empties execute in that same cycle. Interrupts will
  make the cancel essential (step 3). The divider's own test already covers it.
- Choices made while building: `mtvec` has direct mode only; `mstatus.MPP` always reads machine mode until user mode
  exists (step 4); `ebreak` leaves `mtval` at 0; `wfi`, `fence` and `fence.i` act as no-ops for now.
- **Parameters (2026-12-19):** the trap logic follows `DATA_WIDTH`, and the core has `RESET_PC`, `MTVEC_RESET` and one
  flag per extension. When supervisor mode or user mode are built, set the flag's default to 1 and remove its
  check in `riscv_module.v`: `misa` and the list of legal instructions are already prepared. The full core still builds
  only at 32 bits. The default core is proven identical to the one before this change.
- **Trace port and Spike (2026-12-20):** the core matches Spike on every instruction of our programs and the official
  tests, except where a feature is known to be missing. 5,500 random programs (17 million instructions, 769,000
  traps) showed no difference either.
- **Control registers:** reading all 4,096 addresses on both shows that the core lacks only registers the requirements
  call optional (`mstatush`, `mcountinhibit`, `mhpm*`, the debug triggers), and `time`, which comes with milestone 4.
  They trap, as TRAP-2 asks.

This completes milestone 1.

### Step 3: atomics, interrupts and `fence.i` (milestone 2): done

- **Atomics: done (2026-12-21).** `lr.w` remembers an address, and `sc.w` stores only if nothing has disturbed it. The
  nine `amo` instructions read, change and write a word in one step, holding the memory stage for two extra cycles.
  - All of `rv32ua` passes on the real caches, and 1,500 random programs with atomics (17 million
    instructions) match Spike.
  - Choices: the reservation covers one word; every `sc.w` clears it (ISA-4), and so does every trap, so that an `sc.w`
    never uses a reservation from before a task switch. Spike makes the same choices.
  - A core with `EN_A = 0` is proven identical to the one before atomics.
  - Open for milestone 9: the accelerator's DMA is not locked out during an atomic.
- **Interrupts: done (2026-12-23).** Three inputs (software, timer, external), taken between two instructions. A new
  timer compatible with SiFive's CLINT, at `0x0200_0000`, drives the first two (SOC-1); the external input waits for
  the interrupt controller of milestone 3.
  - Rule 4 is built as written: the interrupt is attached to the instruction in execute. That instruction traps in the
    memory stage like one with a fault, so its memory request never leaves, and it runs after `mret`.
  - `sw/test_irq.S` checks the CLINT, `mip`, the trap registers, masking, priority, and code interrupted about 100
    times: a loop, divides and atomics, every result exact. `rv32ui`, `rv32um` and `rv32ua` pass with a timer
    interrupt every 150 to 405 cycles, with random stalls and on the real caches, and match Spike, which skips the
    core's handlers. 1,500 random programs with interrupts (17.7 million instructions, 39,612 interrupts) match Spike
    as well.
  - An interrupt is taken at most 3 cycles after it becomes pending, not counting cache stalls. Programs that do not
    use interrupts run in exactly as many cycles as before.
  - With the interrupt inputs tied to 0, the core is proven identical to the one before this step.
  - Planted bugs: 15 deliberate mistakes, 11 caught. Two needed new checks: an interrupt that waited for a divide
    instead of cancelling it (the testbench now limits the wait to 8 cycles), and a wrong `mtval` (now checked by
    `test_irq` and by the random programs' handler). The 4 missed ones change nothing software can see: two remove
    guards that this pipeline never needs (no interrupt on a bubble, none during a refetch), one lets a frozen store
    write the CLINT again with the same value, and one delays the timer interrupt by a cycle.
  - Choices: the decision to interrupt is a register, one cycle late, which rule 5 makes safe (every CSR write
    refetches); priority external, then software, then timer, as the specification says; `wfi` stays a no-op, which
    the specification allows; `mtime` counts clock cycles, so the device tree will give the clock frequency as
    `timebase-frequency`; `mtimecmp` starts at its largest value, so nothing interrupts before software asks.
  - Still missing: the `time` register (a CSR copy of `mtime`), in step 6.
- **`fence.i`: done (2026-12-22).** It commits like a CSR write, so everything behind it is fetched again, and the SoC
  empties the L1I. With the write-through L1D (also done), nothing else needs flushing. `fence_i` passes on the real
  caches, and random programs that write and run their own code match Spike.
- **Requirements:** ISA-4, ISA-5, TRAP-6.

**Done when:** `rv32ua` and `fence_i` pass through the real caches, and all earlier suites still pass while a timer
interrupt fires every few hundred cycles.

**Result (2026-12-23):** done. This completes milestone 2.

### Step 4: access faults and user mode (milestones 3 and 4)

- An access to an address with nothing behind it raises a fault, where it used to wrap around inside 256 KB (TRAP-7).
- User mode cannot touch machine-mode registers (PRIV-1).

**Access faults: done (2026-12-23, milestone 3).**
- The core does not know the address map: the SoC tells it, from `rtl/soc/addr_map.v`, whether memory, a device or
  nothing is at the data address in execute, and whether an instruction came from an empty address.
- A load or `lr.w` there gives cause 5, a store, `sc.w` or `amo*.w` cause 7, with the address in `mtval`; atomics on a
  device fault too. An instruction from an empty address (only RAM holds code) gives cause 1 with its PC in `mtval`,
  before anything its bits might say. A misaligned access reports the misalignment instead, as Spike does.
- The checks sit next to the misalignment check, so rule 3 covers them: the request of a faulting access never leaves.
- `sw/test_fault.S` checks every kind, in every corner of the map, and matches Spike instruction by instruction (an
  `sc.w` to an empty address faults on Spike even without a reservation; the core does the same). The random programs
  now include accesses to empty addresses, and 300 of them match Spike.
- With the new inputs saying "everything is memory", the core is proven identical to the one before this step. The
  fault bit travels as its own flip-flop to execute, so that the proof can show it stays 0.
- Planted bugs: 14 deliberate mistakes in the faults and the new devices; all 14 caught (one only after a check was
  made stronger).

**User mode: done (2026-12-23, milestone 4).**
- `mret` with `mstatus.MPP = 00` enters user mode; every trap returns to machine mode with the old mode in MPP. `mret`
  sets MPP to user afterwards and clears MPRV when it goes to user mode. MPP keeps only 11 or 00 (01 and 10 give 00,
  as on Spike); MPRV and TW are stored but have no effect yet.
- In user mode the machine CSRs, `mret`, and `wfi` with TW = 1 are illegal; `cycle` and `instret` need their bit in
  the new `mcounteren`; `ecall` has cause 8; machine interrupts are always taken.
- `sw/test_user.S` matches Spike with `--priv=mu`; `tb_params` checks the CSR file in user mode; `test_irq` checks
  that a machine interrupt is taken in user mode although MIE = 0. The official suites still pass. `EN_U` is now 1 by
  default.
- Planted bugs: 14 in user mode and the boot ROM, 13 caught (one only after `test_irq` got its user-mode section). The
  one missed makes the L1I fetch the RAM word behind a boot-ROM address as well; the ROM's word is still the one used.
- `test_trap` runs an `mret` of its own and now sets MPP to machine first, as machine-mode software must once user
  mode exists; `test_trap` and `test_irq` expect MPP = 00 when they read `mstatus` after an `mret`.

**Done when:** Linux without virtual memory reaches a shell.

**Result (2026-12-24):** done. Linux 6.18.7 without an MMU (machine mode, BusyBox in user mode, built with Buildroot in
`sw/linux/`) boots from the boot ROM on the dedicated Verilator program and answers at the shell after about 380 million
cycles (`sim/run.sh linux`). This completes milestone 4.

### Step 5: supervisor mode and virtual memory (milestone 5)

This is the largest step.

- **Supervisor mode:** a second set of trap registers, and delegation, so that Linux receives its own traps directly.
- **Two TLBs** (instruction and data) of 8 to 16 entries each. They remember recent address translations.
- **A page-table walker** fills them from memory, through the L2.
- **Page faults** for missing pages and forbidden accesses. The hardware never changes page tables itself.
- **Where the TLBs sit:** in front of the caches. The generated caches then need no change; the price is some clock
  speed. Looking up the TLB and the cache side by side is a later option, if each cache way stays at 4 KB or less.
- **Requirements:** ISA-7, PRIV-2, PRIV-4, VM-1 to VM-9.

**Done when:** `rv32si` passes, and `rv32ui`, `rv32um` and `rv32ua` pass in their virtual-memory versions.

**Supervisor mode: done (2026-12-24, step 5a of [milestone5_supervisor_vm.md](milestone5_supervisor_vm.md)).**
Delegation, the supervisor CSRs and interrupts, `sret`, TW, TVM and TSR, and vectored trap addresses. `rv32si` passes
except `dirty`, which needs paging; the new `test_super` matches Spike (`--priv=msu`); 34 of 34 planted bugs are
caught; with `EN_S = 0` the core is proven equal to the milestone-4 core.

**Data translation: done (2026-12-25, step 5b).** An 8-entry data TLB and a walker that reads through the L1D (the
design doc explains why, not the L2); `rv32si` now passes completely and the new `test_vm` matches Spike.

**Step 5 finished (2026-12-25, step 5c).** An 8-entry instruction TLB shares the walker; `rv32ui`, `rv32um` and
`rv32ua` pass in their virtual-memory versions (`env/v`) and match Spike instruction by instruction. 76 planted bugs
over the three steps are caught (the ones that change behaviour), and with `EN_S = 0` the core is proven equal to the
milestone-4 core.

### Step 6: what OpenSBI expects (milestone 6)

`misa` reports the real features, and `time` returns the timer's value (PRIV-5, PRIV-6).

**Done when:** OpenSBI and Linux reach a shell ten times in a row.

---

## 4. Trap rules to agree before writing code

Traps touch every stage, so these rules should be settled first. They are a proposal for this pipeline:

1. **Find every fault by the end of execute.** Decode catches illegal instructions. Execute catches bad alignment,
   empty addresses and page faults.
2. **Take the trap when the faulty instruction is in the memory stage.** Everything older finishes, and everything younger
   is dropped.
3. **Block the store behind it.** A store leaves from execute, so its request must be stopped in the very cycle an older
   instruction traps.
4. **Attach an interrupt to the instruction in execute,** before its own request leaves. The instruction in the memory stage
   always finishes, so no device is ever read twice.
5. **Refetch after a change of state.** After a CSR write, `mret`, `sret`, `fence.i` or `sfence.vma`, everything behind it
   is fetched again.
6. **A trap cancels a running divide.** The divide runs again after the trap returns.

---

## 5. Out-of-order (milestone 10)

### 5.1 What it means

- **In-order (today):** if one instruction waits, everything behind it waits too.
- **Out-of-order:** later instructions that do not depend on the waiting one go ahead. Results are still put back in
  program order at the end, so software sees no difference.

### 5.2 Would it help?

- **Linux and ordinary programs: yes, more than before.** They miss in the cache often, and an out-of-order core can
  do other work meanwhile.
- **Matmul jobs: no.** That time goes into the accelerator and into moving data.

### 5.3 What has to be added

| New part | What it does | What the core has today |
|---|---|---|
| **Branch prediction** | Guesses branches early, so there is always work to look ahead at | It assumes "not taken" and loses 2 cycles when wrong |
| **Register renaming** (about 64 physical registers) | Removes false conflicts when two instructions reuse a register name | 32 registers, used directly |
| **Issue queue** | Holds waiting instructions and starts any that are ready | Forwarding and a one-cycle stall |
| **Reorder buffer** | Remembers the program order, finishes instructions in order, and undoes wrong guesses | The pipeline is in order by construction |
| **Several execution units** | Work side by side | One ALU |
| **Load and store queues** | Keep memory accesses in a safe order | Not needed |
| **Non-blocking data cache** | Keeps working while a miss is being fetched | The whole core freezes on a miss |

The non-blocking cache matters most. Without it, an out-of-order core would still stop at every miss.

### 5.4 Rules to keep from the start

These come from the requirements (OOO-1 to OOO-6), and each is cheaper to design in than to add later:

"Commit" is the moment an instruction is certain to finish: everything before it has finished, and nothing can cancel it.

- Traps, CSR instructions and fences act only at commit, and drop everything younger.
- Stores and device accesses leave the core only after commit. A device is never read on a guess.
- Atomics never run on a guess.
- Every execution unit can be cancelled.
- Each cache port has its own handshake, replacing the single `freeze` signal.

### 5.5 Stages

| Stage | Build | Useful by itself? |
|---|---|---|
| A | Branch prediction on the in-order core | Yes; possible any time after milestone 6 |
| B | Scoreboard: instructions start in order, but a long divide or a slow load finishes in the background | Yes |
| C | Reorder buffer, renaming and issue queue, for ALU instructions only | Partly |
| D | Load and store queues | Partly |
| E | Non-blocking data cache | Needed for the real benefit |

### 5.6 Cost

| | In-order core | Small out-of-order core |
|---|---|---|
| Area in sky130 | about 0.12 mm² before the multiply/divide unit | roughly 3 to 5 times larger (a rule of thumb, not measured) |
| Checking | Test programs, and Spike through the trace port | Every instruction compared with the in-order core |

Open designs worth reading, not copying: BOOM, NaxRiscv and RSD.

---

## 6. Left out, and why

| Item | Why |
|---|---|
| 64-bit | Not in the requirements. It would mean widening the whole core. |
| Compressed instructions | The kernel and programs are built without them |
| Floating point | The same. The accelerator handles the floating-point work. |
| "Run accelerator" instruction | An earlier plan. It would freeze the core until the job ends, and the timer interrupt with it. Linux uses registers and an interrupt. |
| Several cores | Needs caches that keep each other up to date, which is a project of its own |

**A note for the fp16 accelerator:** a program without floating-point hardware checks results in software, rounding after
every addition. The accelerator rounds only once, so the two can differ slightly. Compare with a tolerance scaled to the sum
of |a·b|, not bit for bit.

---

## 7. Finished steps

| Step | Date | Result |
|---|---|---|
| Byte and half-word loads and stores | 2026-11-23 | The L1D has a byte write mask. `sw/test_bytes.S` passes. |
| Multiply and divide | 2026-12-15 | A multiply costs one extra cycle when its result is needed at once; a divide takes about 34 cycles. `sw/test_muldiv.S` passes 134 checks. About 52,000 µm² in a synthesis sketch. |
| Cycle and instruction counters, core ID | 2026-12-15 | `sw/test_csr.S` passes. `cycle` matches the SoC's own counter. About 6,200 µm². |
| `jalr` fix and divider cancel | 2026-12-16 | `sw/test_core.S` and `sim/tb_divider.v` pass. The official tests run in `sim/`. |

None of these has been through OpenLane yet. One run of the SoC will check them all, together with the antenna fix.
