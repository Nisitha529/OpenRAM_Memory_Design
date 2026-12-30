# Proposal: coherent accelerator DMA through ownership and line invalidation

**Status:** built, 2026-12-30, with the recommended choices of section 9. Section 12 has the results. Sections 1 to
11 are the proposal as accepted, corrected where the build taught something (marked "Built:").
**Replaces:** the shared-L1D plan written the same day, in which the accelerator would have worked through the L1D.
**Requirements met:** MEM-2 (DMA coherent with the L1D in hardware) and ACC-3 (full 32-bit DMA addresses).

## 1. Summary

**The problem today**
- The accelerator's DMA reads and writes the L2 directly; it never goes through the L1D.
- After a job, the L1D may still hold old copies of the result matrix C. So software has to empty the whole L1D through
  SYSCTRL before it reads C.
- The DMA reaches only the first 256 KB of RAM, which under Linux belongs to OpenSBI.

**The approach: three parts that work together**

1. **An ownership rule (software).** From START until DONE, the accelerator owns its buffers A, B and C. The CPU does
   not read or write them in that time. Buffers are aligned to cache lines, so no other data shares their lines.
2. **Line invalidation (hardware).** Each time the DMA writes a line into the L2, the L1D drops its copy of that same
   line, if it has one.
3. **Write-through L1D (already built).** Every CPU store reaches the L2 before the core moves on, so the DMA always
   reads fresh inputs.

**What this gives**
- The DMA keeps today's speed: whole 128-bit lines straight to the L2.
- The CPU's L1D is not shared with the accelerator and doesn't fill up with matrix data. The only lines it loses are
  stale copies of C.
- Software needs no flush or invalidate calls.

| Block | Change | Size |
|---|---|---|
| L1D tag array | Gains a "drop this line if its tag matches" input. Always built from flip-flops, in every flow | Small |
| Generated L1D (`cache/output/l1d/l1d.v`) | A scripted patch passes the new input through to the tag array, re-applied after every regeneration | Small |
| `l2_arbiter` | Reports each accepted DMA write (its line address) to the L1D | Tiny |
| DMA guard (new, in `riscv_soc.v`) | Lets only RAM addresses through, and reports anything else as an error | Small |
| `matmul_accel` | 32-bit DMA addresses (`LINE_ADDR_W` 14 → 28) and an error bit in STATUS | Small in RTL, but the chip macro must be hardened again |
| SYSCTRL | Its invalidate is no longer needed after a job; kept for debugging | None |
| Tests, harness, device tree, docs | Sections 6 and 7 | Medium |

**Unchanged:** the core, the accelerator's compute and DMA logic, the L1I, the L2, and the L2 arbiter's priorities.

## 2. Before and after

```
today                                        after
core ──► L1D ──► l2_arbiter ──► L2           core ──► L1D ◄── "drop line X" ──┐
                   ▲                                   │                      │
accelerator DMA ───┘                                   ▼                      │
(old copies of C can stay in the L1D)        accelerator DMA ──► guard ──► l2_arbiter ──► L2
                                             (each accepted DMA write of line X ───┘)
```

## 3. Why the rule alone is not enough

The ownership rule describes the job correctly: the accelerator works on lines the CPU has handed over. But a cache
keeps lines from **before** the handoff until something pushes them out. Three ordinary cases:

| Case | How an old copy of C gets into the L1D |
|---|---|
| Buffer reuse | The driver reads C after job 1, so those lines are now in the L1D. Job 2 writes new results to the L2, and the driver's next read of C would hit the old job-1 lines |
| Buffer preparation | Linux's `dma_alloc_coherent` zeroes the buffer it returns. Those stores pass through the L1D, so C's lines are cached before the first job starts |
| Shared lines | If any other variable sits in the same 16-byte line as part of C, using that variable brings the line into the L1D |

The hardware half of the approach takes care of the first two. Line alignment rules out the third.

## 4. Who keeps what correct

| Data | Kept correct by | How |
|---|---|---|
| **A and B**: the CPU writes them, the DMA reads them | The write-through L1D (built) | The L1D answers a store only once the L2 has taken it. The core is in order, so all stores to A and B are in the L2 before the store to CTRL starts the job |
| **C**: the DMA writes it, the CPU reads it | Line invalidation (new) | The L2 arbiter accepts a DMA write of line X, and in the next cycle the L1D drops X if it holds it. After DONE, the CPU's reads of C miss in the L1D and bring the new values from the L2 |
| **All three, during the job** | The ownership rule | This closes the one race the hardware does not cover. If the CPU fetched a line of C just before the DMA wrote it, the fetched (old) data could arrive after the drop and stay in the L1D. The rule forbids that access |
| **DONE means results are visible** | Built | The accelerator raises `done` only after its last write is answered, which is after that write's drop has taken effect |

Two things fall out of this design:
- **It depends on the L1D staying write-through.** Dropping a line never loses data, because the L2 already has
  everything the CPU wrote. With a write-back L1D, A and B would also need writing back before each job.
- **It keeps the useful part of hw-archsim's protocol.** Start acts as a "release" (CPU data is visible to the
  accelerator) and DONE acts as an "acquire" (accelerator data is visible to the CPU). hw-archsim gets this by sharing
  the L1D. Here the write-through L1D plus line invalidation give the same guarantee, while the DMA keeps its own fast
  path.

## 5. The changes, block by block

### 5.1 L1D tag array: drop one line

**The array today**
- 32 rows. Each holds a valid bit (bit 17) and a 17-bit tag.
- One write port and one read port, both used by the generated L1D controller.

**New input:** a request carrying a line address. At the clock edge, the array splits that address into row (line bits
4:0) and tag (line bits 21:5). If the stored entry is valid and its tag matches, the valid bit is cleared.
- **Only real copies of C are dropped.** CPU data that merely shares a row with C keeps its place.
- **Same row, same cycle as a controller write:** the controller's write is kept, but if it installs the very line
  being dropped, it is written without its valid bit.
- *Built:* the proposal said "the controller's write wins". The L1D unit test showed why that is not enough: the L1D
  writes a refilled line's tag at the edge that ends the cycle in which it answers, and a drop of that same line at
  that edge was lost. Under the ownership rule this cannot happen in the SoC, but the fix is one compare, and now a
  dropped line is never valid after the edge of its drop, whatever the timing.

**Why flip-flops in every flow (choice 9a)**
- An SRAM macro cannot compare and clear in place.
- The chip build already uses flip-flops for this array (`rtl/mem_ff/l1d_tag_array.v`). The default simulation flow
  uses OpenRAM models (`SRAM_TECH=scn4m_subm`).
- The array is only 32 × 18 = 576 bits. So it becomes always flip-flops, like `l2_use_array`: it moves to `rtl/mem/`,
  and `cache/build_srams.sh` and `sim/run.sh` stop treating it as an SRAM.
- The flip-flop array behaves cycle for cycle like the SRAM model ([ff_ram_1r1w.v](../rtl/mem/ff_ram_1r1w.v)), so
  CPU timing must not change. That is one of the checks in section 7.
- The same holds for the FreePDK45 plan: the tag array stays in flip-flops even if the data array becomes an OpenRAM
  macro.

### 5.2 Generated L1D: pass the input through

`cache/output/l1d/l1d.v` comes from OpenCache. A small script (suggested: `cache/patch_l1d_invalidate.py`) changes it
after generation:
- it adds the request input and its line address to the module's ports;
- it connects them to the tag array instance.

The script must refuse to run, with a clear message, if the generated code no longer looks as expected. The README's
cache-generation steps gain one line that runs it. The controller logic itself is not touched.

### 5.3 L2 arbiter: report DMA writes

The arbiter already decides each cycle whether a DMA request goes through (`x_go` in
[l2_arbiter.v](../rtl/mem/l2_arbiter.v)). New output: when a DMA **write** goes through, its line address is sent to the
L1D as a drop request. DMA reads send nothing.

**It is registered, so the drop happens one cycle after acceptance.** The arbiter's decision depends on both caches'
stall signals, and feeding that straight into the tag flip-flops would make a long path. The one-cycle delay is safe:
- the earliest the L2 can answer is the cycle after acceptance;
- `done` can rise no earlier than the same edge at which the drop happens;
- the CPU's first read of C comes several cycles after it sees `done`.

The DMA line (128 bits) and the L1D line (16 bytes) are the same size, so one DMA write means exactly one drop. If line
sizes ever change, they must change together.

### 5.4 DMA guard and 32-bit addresses

**Accelerator**
- `LINE_ADDR_W` goes from 14 to 28. The base registers then hold address bits 31:4, so writing `0x8200_1000` reads back
  `0x8200_1000`, as ACC-3 asks.
- New error input, recorded as STATUS bit 2 and cleared at the next start.
- Nothing else in the accelerator changes. The header comment loses "write dirty L1D lines back before a job and drop
  stale L1D copies of C afterwards", and gains the ownership rule.

**Guard (in `riscv_soc.v`, between the accelerator and the L2 arbiter)**
- It checks every DMA request, not just the base registers. That also catches a job that starts inside RAM and runs off
  its end.
- A line inside RAM (`0x8000_0000` to `0x83FF_FFFF`) goes through unchanged.
- Any other line never reaches the L2: a read returns zeros, a write is dropped, and the error input is raised.
- The job still finishes and raises `done`, so software always sees an end, then checks the error bit.
- The guard protects the boot ROM and the devices. It cannot protect OpenSBI's part of RAM: like any DMA device without
  an IOMMU, the accelerator is not checked by PMP, so the driver must hand it correct buffers.

**Harness stub:** `sim/harness/accel_stub.v` gets the same parameter and input.

### 5.5 What does not change

- **The L1I.** DMA writes do not drop instruction lines. Running code from accelerator buffers is not supported (it
  would need `fence.i`, like any code change).
- **SYSCTRL invalidate.** It stays, as a debugging tool and as the recovery path if software breaks the rule (choice 9c).
- **The accelerator's DMA state machine.**
- **The L2 arbiter's priorities:** L1D, then L1I, then DMA.

## 6. Software

### 6.1 The rules software must keep

1. A, B and C start on a 16-byte boundary and fill whole 16-byte lines, with nothing else in those lines. The
   accelerator already writes C in whole lines, so its size is rounded up to 16 bytes.
2. Between the store that starts a job and the moment STATUS shows DONE, the CPU does not touch A, B or C.
3. Nothing more: no flush and no invalidate.

**If rule 2 is broken:** the read itself may return old or new data, and a stale line can stay in the L1D after DONE.
The SYSCTRL invalidate clears it.

### 6.2 Linux

**Device tree:** `sw/boot/devicetree.py` adds `dma-coherent` to `accelerator@40000000`, and `rtl/soc/bootrom.v` is
regenerated. Linux on RISC-V already assumes devices are coherent unless the device tree says `dma-noncoherent`. Until
now that assumption was false for this accelerator; after this change it is true.

**The milestone 8 driver**
- Allocates A, B and C with `dma_alloc_coherent`. That memory is page-aligned, which covers rule 1.
- Copies the user's matrices in, starts the job, waits for DONE, copies C out.
- Rule 2 holds naturally, because only the driver touches these buffers. Reusing them for job after job is safe: that
  is the buffer-reuse case the hardware handles.
- If the buffers are ever mapped into a user program (zero-copy), that program must keep rule 2 as well.

### 6.3 Bare-metal tests

**`sw/test_matmul.S`**
- Drop the SYSCTRL invalidate after the job.
- Keep pre-filling C with markers through the cache. Until now those markers showed why the invalidate was needed; now
  they prove the hardware drops the stale lines.
- Move A, B and C above 256 KB, for example near the top of RAM, to exercise the new address range.

**New tests** (*built:* all in one program, `sw/test_dma.S`, with 4×4 jobs and the buffers at 512 KB)

| Test | What it checks |
|---|---|
| Buffer reuse | Run a job and read C (so C is cached). Run a second job on the same C with different inputs. C must now hold the second job's results |
| Bystander | CPU data at addresses that share L1D rows with C (512 bytes apart) is read before and after a job and timed with SYSCTRL's CYCLES counter. It must still hit, which proves only C's own lines were dropped |
| Out-of-RAM address | A base outside RAM must set STATUS bit 2, still reach DONE, and leave RAM untouched. *Built:* two cases, a base of A outside RAM (its reads come back as zeros) and a C that starts in the last line of RAM and runs past its end. The second also checks that RAM where the refused lines would have landed without the guard (the program's code at `0x8000_0000`) is unchanged |

## 7. Order of work and checks

1. **Tag array and patch.** Build the flip-flop tag array with the drop input and the `l1d.v` patch script. Extend
   `sim/tb_l1d.v`:
   - random drop requests interleaved with CPU traffic, while the testbench changes the memory behind the dropped
     lines;
   - every read must return the current memory contents;
   - lines sharing a row but with different tags must still hit.
2. **SoC wiring.** Add the arbiter's drop output, connect it to the L1D, add the DMA guard, set `LINE_ADDR_W = 28` with
   the error bit, and update the stub and `tb_matmul_accel.v`.
3. **Tests.** Update `test_matmul.S`, add the three new tests, and run `tb_matmul_accel` and `test_matmul`.
4. **Planted bugs.** Each of these must be caught:

   | Planted bug | Caught by |
   |---|---|
   | No drop at all | Markers and buffer reuse |
   | Drops on DMA reads instead of writes | Markers |
   | Wrong row bits | Markers |
   | Drop without the tag compare | Bystander timing |
   | Guard missing | Out-of-RAM test |

   *Built:* all caught; section 12 has the details. "Wrong row bits" taught one thing. Dropping the neighbouring line
   (line address XOR 1) is *not* caught by the markers, because C covers whole pairs of lines: writing line 2k drops
   2k + 1 and the other way round, so every line of C is still dropped. Only the lone line of C at the end of RAM
   shows it. A wrong tag bit is caught by the markers at once.

5. **The CPU must be unchanged.** Run the full regression (31 programs), 1,200 random programs, ten jittered
   `linux-mmu` boots and `linux-rust`.
   - With the accelerator idle there are no drops, and the flip-flop tag array keeps the SRAM's timing.
   - So cycle counts must be identical to today's in both `SRAM_TECH` flows.
6. **Job timing.** The DMA path is unchanged apart from the guard, so `test_matmul`'s job cycles must also match today's.
7. **Docs.** Device tree, `README.md` (the cache-generation steps and the accelerator text), `docs/ROADMAP.md`, and the
   comments in `riscv_soc.v`, `l2_arbiter.v` and `matmul_accel.v`.
8. **Chip, later.**
   - The accelerator macro gains 14 address pins and one input, so harden it again (`asic/systolic_array`).
   - Then rerun the hierarchical SoC (`asic/riscv_soc_hier`), which also picks up the tag array change.
   - These are long runs, best at night.
   - *Built:* the roadmap builds the chip from a tag made before milestone 3, so the chip track does not need this.
     Hardening the accelerator again matters only for `sim/run.sh gl-accel`, whose old netlists no longer fit the
     new ports, and for a future chip of the main line.

## 8. Costs, risks and the alternatives

### 8.1 Costs and risks

| Item | Detail | How bad |
|---|---|---|
| Patch on generated code | `l1d.v` must be patched after every OpenCache run | Low, if the script checks the code it patches and fails loudly |
| Tag array in flip-flops everywhere | 576 bits | Already the case in the chip build |
| Software rule | Breaking rule 2 can leave a stale line | The driver is the only user. SYSCTRL invalidate is the recovery path |
| Timing | One 17-bit compare on a registered request, in front of the tag flip-flops | Low |
| Chip | The accelerator macro and the top level must be hardened again | Long runs, at night |

### 8.2 Alternatives considered

| Alternative | Why not chosen |
|---|---|
| Accelerator shares the L1D (the hw-archsim model; the earlier plan) | The DMA would drop to 32-bit words through the L1D, about 4× more accesses for a 16×16 job, with every word of C also written to the L2. The CPU would wait for the shared port, and a 4 KB job would push everything out of the 512-byte L1D |
| Empty the whole L1D automatically at DONE | No cache changes, but every job throws away all of the CPU's lines: 32 today, 256 with a 4 KB L1D. It is not "controlled" |
| Never cache a window of buffer memory | The CPU would read C one word at a time from the L2, and word writes to a line-based L2 need a read-merge-write |
| Drop by row only, with the tags kept in an SRAM | Works with any memory technology, but drops CPU lines that merely share a row with C. This is the fallback if the tag array must ever be an SRAM |

## 9. Choices for you

| | Question | Options | Recommended |
|---|---|---|---|
| a | How lines are dropped | Tag-compare drop, with the tag array always flip-flops / drop by row, with tags in an SRAM | **Tag compare**: only real copies of C are lost |
| b | Where the RAM check lives | Guard on every DMA request in the SoC / the accelerator checks its base registers at start | **Guard on every request**: also catches a job that runs past the end of RAM |
| c | SYSCTRL invalidate | Keep for debugging and recovery / remove | **Keep** |
| d | When | Before the milestone 8 driver / after it (driver starts with `CTRL = 1`) | **Before**: the driver uses DMA from the start |
| e | Speed up the DMA in the same change | Now / later (section 10) | **Later**, after measuring, together with the larger-caches decision |

## 10. Later: speeding up the DMA (separate from coherence)

Counted from the DMA state machine, assuming every L2 access hits:

| Part of a 16×16 job | Cycles | Why |
|---|---|---|
| Loading A and B | at least 768 | 128 lines × 6 cycles: the accelerator requests a line, waits for it, unpacks it one word per cycle, and only then requests the next |
| Storing C | at least 512 | 128 lines × 4 cycles |
| Compute | 384 | 4 tiles × 96 cycles on the 8×8 array |

The 2 KB L2 is smaller than the 4 KB such a job touches, so real runs also miss to DRAM.

Larger cache lines would help little while the accelerator unpacks one word per cycle. The useful steps, in order:
1. Request the next line while unpacking the current one (one extra line buffer).
2. Write several words per cycle into the accelerator's buffers.
3. A larger L2 (`docs/larger_caches_proposal.md`).

If the line size changes, the L1D line and the DMA line must stay equal (section 5.3). That means regenerating all three
caches, so it belongs with the larger-caches change.

## 11. Effect on the roadmap

- **Milestone 8, step 1 (DMA and caches):** solved by this change.
- **Memory step 6 ("hardware empties the L1D when an accelerator job ends"):** replaced by line invalidation.
- **The open question "How does the accelerator's direct memory path stay coherent?":** answered for the L1D. *Built:*
  that question is about the path past the L2 planned for 4096 × 4096 matrices; such a path would still have to check
  the L2 or use an uncached area. The roadmap now says so.
- **Accelerator step 2:** its "full 32-bit DMA addresses" part is done here. The interrupt, its enable and clear bits,
  and the stop bit stay in milestone 9.
- **Milestone 9:** its "coherent DMA" column is already met, and the interrupt work remains.
- `docs/ROADMAP.md` will be updated once this proposal is accepted.

## 12. Results (built 2026-12-30)

### 12.1 What was built

| File | Change |
|---|---|
| `rtl/mem/l1d_tag_array.v` (moved from `rtl/mem_ff/`) | Always flip-flops; drop port with tag compare; a same-row controller write keeps its entry but loses the valid bit if it is the dropped line |
| `cache/patch_l1d_invalidate.py` (new) | Adds `inv_csb` / `inv_addr` to the generated `l1d.v` and wires them to the tag array; checks the generated code and refuses to patch if it looks different; running it twice changes nothing |
| `cache/output/l1d/l1d.v` | Patched by that script (two ports, three connections, a note at the top) |
| `rtl/mem/l2_arbiter.v` | Drop request (from flip-flops) for every DMA write that goes through |
| `rtl/soc/riscv_soc.v` | DMA guard (only RAM lines reach the L2), drop wiring, comments |
| `rtl/accel/matmul_accel.v` | `LINE_ADDR_W` 28 (32-bit addresses, read back in full), `m_err` input, STATUS bit 2 |
| `sim/tb_l1d.v`, `sim/tb_matmul_accel.v`, `sim/harness/accel_stub.v`, `sim/run.sh` | Drop traffic and directed drop checks; 32-bit bases and the error bit; the new ports; `test_dma` in `sim/run.sh all` |
| `sw/test_dma.S` (new), `sw/test_matmul.S`, `sw/Makefile` | The coherence tests; no flush or invalidate in `test_matmul`, timed from the start to done |
| `sw/boot/devicetree.py`, `rtl/soc/bootrom.v` | `dma-coherent` on the accelerator node |

### 12.2 Checks

| Check | Result |
|---|---|
| L1D unit test (`sim/run.sh l1d`) | PASS with both data-array models: 2,000 accesses, 456 DMA writes (124 dropped a line the cache held, 215 came during a CPU access to another line), 48 directed reads |
| Tag array planted bugs | No drop, a drop without the tag compare, the controller's write winning over a same-line drop: all caught by the L1D unit test |
| Accelerator unit test (`sim/run.sh accel 4/8/16`) | PASS, 14 products each, with 32-bit base addresses read back and the error bit; DMA cycle counts the same as before (2,689 for 16×16) |
| `test_matmul` | PASS with no invalidate: C is read right after DONE, through stale markers |
| `test_dma` | PASS, all 14 checks, 5,082 cycles. Bystander: a hit takes 2 cycles, a miss 8, the bystander after the job 2. One 4×4 job: 177 cycles |
| SoC planted bugs (scratch copies) | All caught (table below) |
| Full regression (`sim/run.sh all`) | PASS. Every program's cycle counts are the same as before the change, in the default flow (OpenRAM models) and with flip-flop memories; the official tests, the Spike comparison and the 200 random programs give the same summaries, down to instruction and interrupt counts |
| DMA timing | The old `test_matmul` program (with its flush and invalidate) gives the same numbers on the new SoC as on the old one: 843,603 cycles, jobs of 2,621 and 813 cycles. The new program's jobs take 2,634 and 820 cycles only because its code moved (other instruction-cache misses compete with the DMA at the L2) |
| Linux with the old boot ROM | `linux-mmu` (seed 1): 879,755,132 cycles, the same as before; `linux-rust`: 817,326,553 cycles, the same as before |
| Linux with `dma-coherent` in the device tree | `linux-mmu` (seed 1) PASS at 880,623,893 cycles, `linux-rust` PASS at 816,634,923 cycles: both within 0.1 % of before, because the kernel reads a slightly different tree. No new DMA messages or warnings in the kernel log. `test_boot` and the harness check, which also start from the boot ROM, take the same cycles as before |
| Verilator lint (`-Wall`, whole SoC) | No new warnings |

| Planted bug | `test_matmul` | `test_dma` |
|---|---|---|
| No drop at all | fails (check 1) | fails (check 2) |
| Drops on DMA reads instead of writes | fails (check 1) | fails (check 2) |
| Drops a line with another tag | fails (check 1) | fails (check 2) |
| Drops the neighbouring line | passes | fails (check 12) |
| Drop without the tag compare | passes | fails (check 7, bystander timing) |
| Guard missing | passes | fails (check 9) |

### 12.3 Left open

- `sim/run.sh gl-accel` needs a new accelerator netlist: the old ones have the 14-bit DMA port and no `m_err`.
- `docs/fp16_accelerator_design.md` still lists "invalidate the L1 data cache" as a step of a job; with coherent DMA that
  step is no longer needed.
