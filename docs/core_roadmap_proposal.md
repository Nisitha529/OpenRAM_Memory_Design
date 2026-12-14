# RISC-V Core: Upgrade Pathway and the Out-of-Order Option

This proposal answers two questions:

1. What is left to do on the core so it can drive the new matmul accelerator well?
2. What would it take to turn the in-order core into an out-of-order core?

In this SoC, the core does not do the multiplication. Its job is to prepare the data, start the accelerator, and wait.
Keep that in mind when judging each change.

---

## 1. Where the core is today

| Item | Status |
|---|---|
| Byte and half-word loads and stores (`lb`, `lh`, `lbu`, `lhu`, `sb`, `sh`) | **Done** (2026-11-23). The L1D cache has a byte write mask. `sw/test_bytes.S` passes. |
| Multiply/divide (M extension) | **Done** (2026-12-15). Multiply takes 2 cycles; divide takes 33. `sw/test_muldiv.S` passes (134 checks). |
| ALU and adder width parameter (`DATA_WIDTH`) | **Done**, as preparation for 64-bit. It does no harm at 32 bits, but 64-bit is not on the plan. |
| Cycle counter and core ID | **Done** (2026-12-15). `cycle`, `instret`, `mhartid` via `csrr`. `sw/test_csr.S` passes. |
| "Run accelerator" instruction | Not started; waits for the accelerator redesign |
| Floating point (Zfinx) | Not started |

**Regression on 2026-12-13:** `sim/run.sh all` passes:
- every program in both the perfect-memory and cached runs, with identical final registers;
- the L1D unit test;
- the accelerator test.

**Not yet checked in layout:**
- The byte/half-word change has not been through OpenLane. The core is built inside the SoC top level, so any core
  change needs a new full run of the hierarchical SoC (about 7 hours).
- The last run (`soc_hier_run4`, antenna fix) stopped before its DRC and LVS checks.
- The custom antenna-repair step it uses exists only in `/data/OpenLane/designs/riscv_soc_hier/plugins`. It should be
  copied into `asic/riscv_soc_hier/`.

---

## 2. The pathway for the remaining steps

The order stays as agreed. Each step ends with a test that proves it works.

### Step 2: multiply and divide (M extension)

- **Why:** address and size arithmetic (row offsets, tile counts, splitting the work), and C code compiled with
  multiply and divide. Today the test programs multiply with a slow shift-and-add loop.
- **How:**
  - **Multiply** takes two cycles, spread over the execute and memory stages. Its result enters writeback through the
    unused fourth input of the result selector. The core's existing load-use stall then covers it automatically: an
    instruction that needs the product right away waits one cycle, exactly as after a load.
  - **Divide** is a step-by-step unit taking about 33 cycles. It holds the whole pipeline with the existing `freeze`
    signal, the same way a cache miss does.
  - **All eight instructions** are needed (mul, mulh, mulhsu, mulhu, div, divu, rem, remu). The compiler uses
    divide and remainder for `/` and `%`, and the core has no trap to fall back on.
- **Done when:**
  - a new `sw/test_muldiv.S` passes in both the perfect-memory and cached runs;
  - including the corner cases: divide by zero, and the most negative number divided by −1;
  - and C compiled for `rv32im` runs.
- **Status (2026-12-15): done**, as described above.
  - `test_muldiv` passes 134 checks in both runs, and the full regression passes.
  - On the cached SoC, a divide costs about 34 cycles, and a multiply costs one extra cycle when the next instruction
    uses it.
  - The unit is about 52,000 µm² in a synthesis sketch, and both paths fit the 35 ns clock at the slow corner.
  - It has not been through OpenLane yet.

### Step 3: cycle counter and core ID

- **Why:** to time the kernel the standard way (like `SIM_START`/`SIM_STOP`), and to give each core its ID if there
  are ever more cores.
- **How:**
  - Read-only access to `cycle`, `instret` and `mhartid` through the `csrr` instruction.
  - The value can pass through the ALU on its unused operand input, so the pipeline barely changes.
  - No traps and no writes are needed.
- **Done when:** timing a loop with `cycle` gives the same count as the SoC's `CYCLES` register.
- **Status (2026-12-15): done.**
  - `cycle`/`instret` (64-bit, with m-mode aliases) and `mhartid`.
  - Each instruction carries a valid bit, so bubbles are not counted.
  - `sw/test_csr.S` passes in both runs, including exact `instret` differences across branches, stalls and
    divides. The full regression passes.
  - Checked against the SoC's `CYCLES` register on a loop of divides, multiplies and cache-missing loads: both
    give 931 cycles on a warm pass. On the cold first pass they can differ by 1, because an instruction-cache miss
    can fall between the two reads of one pair.
  - About 6,200 µm². It has not been through OpenLane yet.

**Suggestion:** do steps 2 and 3 together. Then one OpenLane run of the SoC checks both, plus the byte/half-word
change and the antenna fix.

### Step 4: "run accelerator" instruction

- **Why:** the FAU kernel is called like a function, with its arguments in registers. Today a job needs about 20
  instructions plus a polling loop.
- **How:**
  - Two instructions in the RISC-V custom opcode space. One sends two arguments at a time. The other starts the job
    and waits until it is finished, using `freeze` to hold the pipeline.
  - The SoC can also flush the L1D before the job and invalidate it afterwards on its own, so software no longer
    needs those steps.
- **When:** only after the accelerator redesign is settled (`docs/fp16_accelerator_design.md`, not yet
  implemented), because the argument list depends on it.
- **Done when:** `test_matmul` runs with the new instruction instead of memory-mapped registers, gives the same
  results, and takes fewer cycles.

### Step 5: floating point, in two parts

**The fp16/fp32 decision this step depends on** ([fp16_accelerator_design.md](fp16_accelerator_design.md)):

- The accelerator takes **fp16 inputs** and gives **fp32 results**.
- Inside, each PE adds exactly in an 89-bit fixed-point accumulator, and one converter rounds each result to fp32,
  once, at the end.
- fp32 inputs were ruled out for now. The exact trick would need ~560-bit accumulators, and a real fp32 PE is about
  2.6× larger.

What that means for the core:

1. **Something must turn fp32 data into fp16.**
   - The FAU kernel keeps its matrices as fp32 in memory, and the FAU converts them itself.
   - The best place to do this is the **accelerator's DMA path**: a small converter per lane as words are unpacked.
   - Doing it on the core would add a full extra pass over the data. That is the wrong trade, because memory
     bandwidth is already the limit ([scaling_4096_proposal.md](scaling_4096_proposal.md)).
2. **The core cannot reuse an fp32 adder from the accelerator.** The chosen PE has none. The core's floating-point
   unit is new hardware.
3. **The CPU's own check will not match the accelerator bit for bit.**
   - A CPU multiply-add loop rounds after every add, so it is *less* accurate than the accelerator.
   - Compare with a tolerance scaled to the sum of |a·b|, not to the result.
   - Before the core has floating point, compare against exact values computed on the PC at build time.

The two parts:

- **5a. fp16 ↔ fp32 conversion only** (Zhinxmin: `fcvt.h.s`, `fcvt.s.h`, values in the normal registers).
  - It is small: one rounding converter, with no adder or multiplier.
  - It lets test programs prepare and inspect fp16 data. The core's new `lh`/`sh` already move 16-bit values.
  - Useful as soon as the fp16 accelerator exists.
- **5b. fp32 arithmetic** (Zfinx: add, subtract, multiply, multiply-add, compare, convert).
  - Only for the CPU comparison version of the matmul and for checking results on the core.
  - Zfinx keeps floating-point values in the normal registers. Compared with the full F extension, that means no
    second register file and no new load/store instructions.
  - It is the largest step, so it comes last.

**Done when:** a small floating-point test matches results computed on the PC.

---

## 3. Converting the core to out-of-order

### 3.1 What it means

- **In-order (today):** instructions run strictly in program order. If one has to wait, for example for a cache miss
  or a long divide, everything behind it waits too.
- **Out-of-order:** later instructions that do not depend on the waiting one go ahead. Results are still put back in
  program order at the end (called "retiring"), so the program behaves exactly as if it had run in order.

### 3.2 The parts that have to be added

| New part | What it does | What the core has today |
|---|---|---|
| **Branch prediction** (target buffer, direction predictor, return-address stack) | Guesses branches early, so there is always useful work to look ahead at | None: it assumes "not taken" and corrects in the execute stage, losing 2 cycles |
| **Register renaming** (rename table, free list, about 64 physical registers) | Removes fake dependencies when two unrelated instructions reuse the same register name | 32 registers, used directly |
| **Issue queue** (reservation stations) with wake-up and select | Holds waiting instructions and starts any whose inputs are ready, in any order | The hazard unit: forwarding plus a one-cycle load-use stall |
| **Reorder buffer** | Remembers program order; retires results in order; gives an undo point after a wrong guess | The pipeline registers, which are in order by construction |
| **Several execution units** plus a result broadcast | ALU, branch, load/store and multiply/divide working side by side | One ALU |
| **Load and store queues** | Let a load pass an older store only when their addresses differ; write stores to the cache only at retirement; forward store data to later loads | Not needed |
| **Non-blocking data cache** | Keeps serving other accesses while a miss is being fetched | The OpenCache L1D blocks, and the whole core freezes on a miss |
| **Recovery logic** | After a wrong branch guess: throw away younger instructions and restore the rename table | Flushing two pipeline stages |
| **A non-speculative path** | Memory-mapped registers, accelerator commands, CSR reads and fences run only when they are the oldest instruction, because they cannot be undone | Not needed |

An out-of-order core usually also fetches and decodes **two instructions per cycle**. With only one, much of the
benefit is lost.

The non-blocking cache is the hardest part to skip. Hiding memory delay is the main reason to go out-of-order, but
today's caches stop everything on a miss. Without a new cache controller, an out-of-order core would still freeze on
every miss.

### 3.3 What it costs

| | Today's in-order core | Small out-of-order core (rough estimate) |
|---|---|---|
| Area in sky130 | about 0.12 mm² (15.4k cells, from the `riscv_core` run) | several times larger: roughly 3–5× for one instruction per cycle, more for two |
| Timing | one simple loop per stage | wake-up and select must finish in one cycle, which is hard at a fast clock |
| Caches | blocking, generated by OpenCache | needs a non-blocking L1D, which means a new controller |
| Verification | test programs plus a register comparison | much harder: every retired instruction should be checked against an instruction-set simulator such as Spike |

The area figure is a rule of thumb, not a measurement. It should be checked with a synthesis sketch before any
decision.

### 3.4 Would it help this SoC?

**Very little.** Out-of-order execution speeds up general programs that miss in the cache and have long operations.
In this SoC the core mostly configures the accelerator and waits. The matmul time goes into the accelerator and,
above all, into moving data: `docs/scaling_4096_proposal.md` shows that memory bandwidth is the main limit. A faster
core does not move data any faster.

### 3.5 If you want to build it anyway (it is a great learning project)

Go in small stages. Keep today's core as the reference, and build the new core as a separate module. Both must give
identical final registers on the same test programs, which the existing perfect-memory vs. cached comparison already
checks.

| Stage | What to build | What you learn | Useful by itself? |
|---|---|---|---|
| A | Branch prediction on the in-order core | Prediction and recovery | Yes: fewer lost cycles on loops |
| B | **Scoreboard:** instructions still start in order, but may finish out of order. A long divide or a slow load finishes in the background while independent instructions continue. | Tracking dependencies | Yes, once the 33-cycle divider exists |
| C | Reorder buffer, register renaming and issue queue, for ALU instructions only; loads and stores stay in order | The core of out-of-order execution | Partly |
| D | Load and store queues | Memory ordering | Partly |
| E | Non-blocking data cache | Hiding memory delay | Needed for the real benefit |

Stage B is the natural first step after the multiply/divide unit. It is small, and it uses what step 2 builds.

To study, not to copy, there are existing open RISC-V out-of-order cores: BOOM (Berkeley, written in Chisel),
NaxRiscv (SpinalHDL) and RSD (SystemVerilog).

---

## 4. Recommendation

1. Finish **steps 2 and 3** (multiply/divide, counters), then run OpenLane on the SoC once.
2. Do **step 4** together with the accelerator redesign.
3. Do **step 5a** (fp16 ↔ fp32 conversion) when the fp16 accelerator exists. Do **step 5b** (fp32 arithmetic) last,
   for the CPU comparison. Put the fp32 → fp16 conversion of the matrices in the accelerator's DMA, not on the core.
4. Treat **out-of-order** as a separate learning project after the core's job is complete. Start with stages A and B,
   which also help the in-order core.
