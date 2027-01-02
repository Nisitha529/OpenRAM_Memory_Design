# Milestone 10: The Out-of-Order Core

**Written:** 2027-01-01
**Part of:** [ROADMAP.md](ROADMAP.md), core step 7 and memory step 7; outline in
[core_roadmap_proposal.md](core_roadmap_proposal.md), section 5
**Finished when:** milestones 1 to 9 pass again on the new core, and every instruction it finishes matches the in-order
core.

**Status (2027-01-01): designed, building has only started.** The decoder, register renaming and the issue queue are
written in `rtl/ooo/`; nothing there has been compiled or tested yet.

---

## 1. What changes, in one page

Today one waiting instruction stops everything behind it. When Linux runs, that is more than half of the time: in 57 %
of the cycles the core waits for a cache. The new core lets later instructions go ahead if they do not need the result
that is missing, and puts everything back into program order at the end.

| | In-order core (today) | Out-of-order core |
|---|---|---|
| Instructions entering per cycle | 1 | 1 |
| Instructions starting per cycle | 1 | Up to 3: one each for the ALU, multiply/divide, and memory |
| Instructions finishing per cycle | 1, in order | 1, in order |
| During a data-cache miss | The whole core stops | Everything that does not need the missing data goes on |
| Branches | Assumes "not taken" | Guesses, and can undo up to 8 wrong guesses |

Entering and finishing one instruction per cycle keeps the core small. It can never be faster than one instruction per
cycle; the gain comes from waiting less, and that is where the time is lost today (about 3 cycles per instruction in
Linux).

**The in-order core stays.** `rtl/core/` is not touched: it is the reference that the new core is compared with, and a
switch in the SoC chooses between the two.

---

## 2. The path of an instruction

| Stage | What happens |
|---|---|
| Fetch (2 cycles) | The address goes to the instruction cache and to the branch predictor at the same time. What comes back waits in a small buffer |
| Decode and rename | The instruction gets a place in the reorder buffer and a new physical register for its result, and goes to one of three queues |
| Issue | In every cycle, each queue sends off its oldest instruction whose operands are ready |
| Execute | ALU, multiply/divide, or the load/store unit |
| Commit | The oldest instruction in the reorder buffer finishes, if its result is there. Only now do traps and stores take effect |

| Part | Size | Why this size |
|---|---|---|
| Reorder buffer | 32 instructions | About what a miss to the off-chip memory leaves time for, at one instruction per cycle |
| Physical registers | 64 | 32 that the program sees and one for each place in the reorder buffer, so they never run out |
| Undo points for branches | 8 | One per branch whose outcome is not known yet |
| Queues | ALU 8, multiply/divide 4, memory 8 | Small enough to search in one cycle |
| Store queue | 8 | Stores wait here until they are certain |
| Loads under way | 8 | |
| Branch predictor | 32 remembered targets, 128 two-bit counters, a small return stack | Loops and function returns are what matters most |

**Reused without changes from the in-order core:** the ALU, the multiplier, the divider, the control registers, the
address-translation buffers and the byte alignment of loads and stores. They are tested, and every piece that stays the
same is one that cannot differ.

---

## 3. Rules that keep it correct

"On a guess" means: before everything older has finished.

| Rule | How it is kept |
|---|---|
| **Traps come in program order** | A trap is only noted when it is found. It is taken when the instruction is the oldest one, and everything younger is thrown away |
| **System instructions are alone** (OOO-1) | Control register accesses, `mret`, `sret`, `fence.i` and `sfence.vma` enter only when the core is empty, and nothing follows until they have finished. Slow, but they are rare and this removes a whole class of mistakes |
| **Stores leave only after commit** (OOO-2) | They wait in the store queue and go to the cache in program order. A younger load takes its value from there |
| **Devices are never touched on a guess** (OOO-2) | A device load runs only when it is the oldest instruction and all older stores are finished. Reading a character from the UART twice would lose one |
| **Atomics are never run on a guess** (OOO-3) | The same as device loads |
| **`fence` waits** (OOO-4) | Until every older access has really arrived |
| **Everything can be cancelled** (OOO-5) | Each instruction carries its place in the program order. After a wrong guess, every part drops what is younger than the branch |
| **Each cache port has its own handshake** (OOO-6) | The global "freeze" signal of the in-order core is gone |
| **Interrupts** | Taken between two instructions at commit, but never after the oldest one has already started something that cannot be undone |

**Order with the accelerator's DMA.** A program (or the driver) writes the matrices and then the start bit. The start bit
is a device store, so it leaves the core only after all older RAM stores have reached the L2, where the DMA reads. The
ownership rule of the coherent DMA stays as it is.

---

## 4. The new data cache

This is the part that matters most: without it the core would still stop at every miss.

- It has the same size as today (512 bytes, lines of 16 bytes), so that a comparison of the two cores is fair.
- **A miss no longer blocks it.** The load is noted and waits; later loads that hit are answered meanwhile. When the line
  arrives, the waiting loads get their data one after the other.
- **Stores collect in a one-line buffer** before they go to the L2, so several stores to one line become one write. All
  memory still receives every store: the cache stays write-through, as the page tables, `fence.i` and the DMA need it.
- **The DMA still drops lines** it has written, now also a line that is just arriving.

---

## 5. Order of work

Each step has its own test and is finished only when that passes.

| Step | Build | Test |
|---|---|---|
| 10a | The data cache alone | Random loads, stores and DMA drops against a model of the memory |
| 10b | The core with simple memories | The test programs and the official suites, with random memory delays and answers out of order |
| 10c | The core in the SoC, with the real caches and devices | `sim/run.sh all` with the new core: milestones 1, 2, 3 and 5, every instruction compared with Spike, random programs |
| 10d | A checker for long runs | It must first agree with the in-order core through a whole Linux boot |
| 10e | Linux on the new core | The runs of milestones 4 and 6 to 9, with the checker on |
| 10f | Measurements | The same programs on both cores, cycle counts side by side |

**Why a checker (10d).** Milestone 10 asks for every instruction to match. Two cores with different timing see
interrupts at different moments, so a Linux boot on one cannot be compared line by line with a boot on the other. The
checker is a small simulator of the instruction set, written in C++ inside the simulation program. It runs along with the
core, one instruction at a time, and compares the address, the result and every store. Only what depends on time comes
from the core: the moment of an interrupt, the values read from devices, and the clock. For programs without such
timing, the two cores' instruction lists are also compared directly.

---

## 6. Risks

| Risk | What is done about it |
|---|---|
| A rare combination of a miss, a wrong guess and a trap goes wrong | Random programs with random delays, and the checker, which stops at the first wrong instruction instead of millions later |
| It matches but is not faster | 10f measures it. The caches are so small that misses dominate; then the larger caches ([larger_caches_proposal.md](larger_caches_proposal.md)) are the next lever, for both cores |
| It is too large for the chip | The chip keeps the in-order core; this one is for simulation first. Its size is estimated with a synthesis run |
