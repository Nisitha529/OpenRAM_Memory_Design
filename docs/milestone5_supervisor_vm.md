# Milestone 5: Supervisor Mode and Virtual Memory

**Written:** 2026-12-24
**Part of:** [ROADMAP.md](ROADMAP.md) (core step 5, memory step 4)
**Requirements:** ISA-7, PRIV-2, PRIV-3 (the CSRs for milestone 5), PRIV-4, VM-1 to VM-9

**Finished when:** `rv32si` passes, and `rv32ui`, `rv32um` and `rv32ua` pass in their virtual-memory versions
(`env/v` of the official tests).

**Status (2026-12-25): finished.** All four steps are done (sections 7, 8 and 9): `rv32si` passes, and `rv32ui`,
`rv32um` and `rv32ua` pass in their virtual-memory versions, the same as Spike instruction by instruction.

---

## 1. What changes, in short

Linux with an MMU runs its kernel in **supervisor mode** (S) and its programs in user mode (U); OpenSBI stays in
machine mode (M) underneath. Every address a program uses is then **virtual**: a table in memory, the page table,
says which physical page each virtual page maps to and what may be done there.

| Part | Today | After milestone 5 |
|---|---|---|
| Modes | Machine and user | Machine, supervisor and user |
| Traps | Always to machine mode | Machine mode can hand chosen traps and interrupts to supervisor mode (delegation) |
| Addresses | Physical everywhere | Virtual in S and U mode when `satp` turns paging on; physical in M mode |
| New instructions | – | `sret`, `sfence.vma` |
| New faults | – | Instruction, load and store page faults (causes 12, 13, 15) |

The machine-mode software of today (our tests, the Linux of milestone 4) does not change: with `satp` at 0, or in
machine mode, nothing is translated.

---

## 2. Supervisor mode

**New CSRs** (requirements, appendix A):

| CSR | What it holds |
|---|---|
| `sstatus` | A view of `mstatus` with the supervisor's fields: SIE, SPIE, SPP, SUM, MXR |
| `sie`, `sip` | Views of `mie` and `mip`, limited to the interrupts machine mode has delegated |
| `stvec`, `sscratch`, `sepc`, `scause`, `stval` | The supervisor's own trap registers, like the machine's |
| `satp` | Paging on or off (bit 31), and the physical page of the page table. Address-space IDs read as 0 (VM-1 allows it) |
| `scounteren` | Which counters user mode may read, as seen from supervisor mode |
| `medeleg`, `mideleg` | Which exceptions and interrupts go to supervisor mode |

**New `mstatus` fields:** SIE, SPIE, SPP (as MIE, MPIE, MPP one level down), SUM (supervisor may read and write user
pages), MXR (loads may read pages that are only executable), and MPRV starts to matter (below). TVM and TSR, which
let machine mode trap `satp`, `sfence.vma` and `sret` in supervisor mode, are optional; Spike has them, so they will be
built if cheap.

**Delegation.** An exception whose bit is set in `medeleg`, raised in S or U mode, goes to supervisor mode: `sepc`,
`scause` and `stval` are written instead of the machine's, SPP records the old mode, SIE moves to SPIE, and the PC goes
to `stvec`. Traps in machine mode always stay in machine mode. Interrupts work the same way with `mideleg`.

**Interrupts.** Three supervisor interrupts are added: software (1), timer (5) and external (9). Machine mode can set
the software and timer ones in `mip` (PRIV-4: OpenSBI passes its timer to Linux that way). The supervisor external
interrupt also comes from the PLIC's context 1, already built. The order of taking them is the specification's:
machine interrupts before supervisor ones; a supervisor interrupt is taken in U mode always, in S mode only with SIE,
and never in M mode.

**`sret`** returns to the mode in SPP. It is illegal in user mode (and in supervisor mode while TSR is set). Like
`mret` it commits in the memory stage and refetches.

---

## 3. Sv32 address translation

### 3.1 The page table

Sv32 splits a 32-bit virtual address into two 10-bit indexes and a 12-bit offset. `satp` points to the first-level
table (4 KB, 1,024 entries of 4 bytes); an entry either points to a second-level table or is itself a **leaf** for a
4 MB megapage. Second-level entries are leaves for 4 KB pages (VM-2: Linux maps itself with 4 MB pages).

A leaf holds the physical page number and the flags V (valid), R, W, X (permissions), U (user page), G (global),
A (accessed) and D (dirty).

### 3.2 TLBs

Walking the table for every access would cost two memory reads each time. Two small **TLBs** remember recent
translations (VM-8):

| | Instruction TLB | Data TLB |
|---|---|---|
| Entries | 8, fully associative | 8, fully associative |
| Replacement | Round robin | Round robin |
| Holds | Virtual page, physical page, flags, megapage bit | The same |
| Emptied by | `sfence.vma`, and a write to `satp` | The same |

An entry is only written from a valid leaf whose permissions are checked again on every hit, so a TLB never holds an
invalid entry (VM-8). `sfence.vma` empties both TLBs completely and ignores its operands (VM-5 allows it). Eight
entries cover 8 pages of 4 KB, or 32 MB in megapages: enough for the kernel's own megapages plus a program's
working set. The size is a parameter.

### 3.3 Where translation sits in the pipeline

Translation happens **in front of the caches**, inside the core, so the generated caches do not change (VM-9 would
allow a parallel lookup later; today's 512-byte ways fit within a page):

- **Data:** the address computed in execute goes through the data TLB in the same cycle. A permission problem is
  then known by the end of execute, as rule 1 of the trap rules asks, and becomes a load or store page fault there,
  blocking the request (rule 3). The physical address goes on to the L1D or the devices.
- **Instructions:** the next fetch address goes through the instruction TLB. A fault travels with the fetched
  instruction to decode, like today's fetch access fault, and becomes an instruction page fault.
- **Device decisions use the translated address** (VM-7): the SoC only ever sees physical addresses, so `addr_map.v`
  needs no change.

Cost: the TLB lookup lengthens the execute-stage path from the ALU to the cache request. For simulation and an FPGA
that is acceptable; the chip track is finished separately.

### 3.4 The page-table walker

On a TLB miss the pipeline holds, like a cache stall, and the **walker** reads one or two entries:

- It reads through the **L1D**, while the pipeline is held. The L1D is write-through, so the L2 and the L1D always
  hold the latest page-table entries a store has written (VM-6), and no new port on the L2 is needed.
- An entry address outside RAM is an access fault for the original access; an entry that says "no" is a page fault.
- The walker never writes the page table: an entry with A = 0, or D = 0 on a store, is a page fault (VM-4), and the
  software sets the bit.
- A walk can be cut short by a trap or a redirect of an older instruction; its result is then thrown away.

**Details settled before step 5b** (from reading the pipeline after step 5a):

| Question | Answer |
|---|---|
| How execute waits | Like a divide: fetch, decode and execute hold, the memory stage gets bubbles, so the older instructions finish and leave the data port free |
| Its operands while it waits | The older instructions drain out, so the values forwarded to execute would disappear and the stale register-file copies would come back. In the first cycle of the wait, execute's pipeline register takes the forwarded values (address base and store data) instead. A divide never needed this, because it keeps its own copies |
| When a walk may start | When nothing older uses the data port: no cache stall and no atomic in its second step. A misaligned access, an interrupt or any other trap on the instruction means no walk at all |
| The port | The walker's reads look like loads to the SoC: same request wires, same answer one cycle later, same cache stalls. Nothing in the SoC changes |
| A page-table entry outside RAM | An access fault for the original access (load or store kind), without reading it |
| A leaf whose physical page lies above 4 GB (Sv32 has 34-bit physical addresses, our SoC 32) | The access goes to nothing: an access fault, as on Spike |
| What the TLB keeps | Only good leaves with A = 1. A fault found by the walk is kept for the waiting instruction only, which then traps; nothing is written to the TLB |
| Which addresses the trace shows | The virtual ones, as in Spike's log; the physical address only goes to the SoC |

### 3.5 The rules of a page fault

| Situation | Fault |
|---|---|
| V = 0, or W = 1 with R = 0, at any level | Page fault |
| A leaf at the first level whose lower physical page bits are not 0 (a misaligned megapage) | Page fault |
| No leaf after two levels | Page fault |
| Fetch from a page without X; load from a page without R (or with only X while MXR = 0); store or AMO to a page without W | Page fault |
| User mode on a page without U; supervisor mode on a page with U (loads and stores allowed with SUM; never fetches) | Page fault |
| A = 0, or D = 0 on a store or AMO | Page fault |

`stval` gets the virtual address. In machine mode nothing is translated, except loads and stores while MPRV = 1 and
MPP is not machine: they are translated with the privilege in MPP, as OpenSBI needs when it reads Linux's memory.

---

## 4. Verification

| Check | What it shows |
|---|---|
| `rv32si` (official, 6 tests) | Supervisor CSRs, `sret`, delegation, `ecall` from S, page-table dirty bits (`dirty`) |
| `rv32ui`, `rv32um`, `rv32ua` with `env/v` | Every instruction again under paging, the test running in user mode with a page table set up by the start-up code |
| New `test_super.S` | Delegation of each exception and interrupt, the supervisor interrupt rules, PRIV-4, `sret`, TSR and TVM |
| New `test_vm.S` | Every row of the fault table, megapages, SUM, MXR, MPRV, `sfence.vma`, a TLB larger working set than the TLB, a walk cut short by a trap |
| Spike, `--priv=msu` | Every instruction of the above, instruction by instruction, as for the earlier milestones |
| Random programs | Later: random code in user mode under a random page table |
| Planted bugs and a formal proof | As before: with `satp` at 0 and no delegation, the core is unchanged |

---

## 5. Steps

| Step | Build | Done when |
|---|---|---|
| 5a (done) | Supervisor mode without paging: the CSRs, delegation, the supervisor interrupts, `sret`, `sfence.vma` as a refetch | `rv32si` passes (it runs without paging); `test_super` matches Spike |
| 5b (done) | The data TLB and the walker; load and store page faults; MPRV, SUM, MXR | `test_vm` (data part) matches Spike |
| 5c (done) | The instruction TLB; instruction page faults | `rv32ui/um/ua` pass in their `env/v` versions; `test_vm` matches Spike |
| 5d (done) | Planted bugs, the proof, documentation | Milestone 5 finished |

Milestone 6 then brings OpenSBI and Linux with virtual memory.

---

## 6. Risks

| Risk | What we do about it |
|---|---|
| The execute stage gets too long for the chip's clock | The chip is a separate track; for the FPGA the TLB lookup can move into its own cycle later |
| A walk through the L1D while the pipeline holds gets tangled with an atomic or a device access in the memory stage | The walker starts only when the memory stage is empty of such work, the same way the L1D invalidate waits today |
| Delegation and the two sets of trap registers multiply the cases | Spike compares every trap, and `test_super` walks every exception through both paths |

---

## 7. Step 5a: what was built and what it showed

Supervisor mode is on by default now (`EN_S = 1`, which needs `EN_U = 1`). With `EN_S = 0` the core is the machine
and user core of milestone 4.

**Decisions made while building it**

| Question | Decision | Why |
|---|---|---|
| Vectored traps (bit 0 of `mtvec` and `stvec`) | Built, in the supervisor build only: an interrupt goes to the base plus 4 times its cause, an exception to the base | A core may offer direct mode only, but Spike has vectored mode and `rv32mi/illegal` uses it once misa shows S. One adder on the trap address |
| Address-space IDs in `satp` | None: they read 0 | A TLB that ignored IDs while software believed in them would mix programs up. Linux tests whether the bits stick and does without them. Spike keeps 9 ID bits, so `test_super` never writes them |
| `wfi` | Still does nothing (a legal choice); illegal in user mode, and in supervisor mode while TW = 1 | As Spike |
| FS (the floating-point state field) | Stored, as Spike does, although there is no floating point | Keeps `mstatus` and `sstatus` the same as on Spike |
| MPP after reset | Machine (11) | The specification leaves it open (Spike: 00); programs set it before they rely on it |

**Spike's machine.** Run without a device tree, Spike has no MMU, so it cleared SUM and MXR and could not stand in
for a core with paging. `sim/run.sh` now gives Spike a small device tree of its own: one hart with the Sv32 MMU and
no devices, so still no timer. Spike then starts in its boot ROM (5 instructions at 0x1000), which
`compare_trace.py` skips. The script also compares an interrupt that both take: software raises the supervisor
interrupts in `mip` or `sip`, so they come at the same instruction on both.

**Bugs found on the way**

| Bug | Found by | Since |
|---|---|---|
| The `sfence.vma` decode looked only at the top seven bits and the register field, so a branch with the same bits was illegal in user mode | The official tests with the timer (6 branch tests) | This step |
| An instruction fetched from an address with nothing behind it in user mode got the instruction bits in `mtval` instead of the address, when the garbage bits looked like a forbidden CSR instruction (the cause was right) | The random programs, once `sret` became legal and sent them to address 0 | Milestone 4 (user mode) |

**Results**

| Check | Result |
|---|---|
| Official tests | `rv32si` 5 of 6 (`dirty` needs paging: step 5b), `rv32mi` 14 of 16 as before, `rv32ui/um/ua` all, with and without the timer |
| Spike, every instruction | All our programs and all official tests in three memory modes: 674,000 instructions and traps, no difference |
| Random programs | 200 programs, three runs each, the same as Spike |
| `test_super` (new, 97 checks) | Passes; the same as Spike in all three memory modes (about 2,300 instructions each, 8 interrupts) |
| `test_devices` | New part: the PLIC's context 1 raises the supervisor external interrupt, not the machine one, and is claimed and completed there |
| Planted bugs | 34 of 34 caught: 33 by `test_super`, one (the PLIC's context 1 cut off) by `test_devices`. Two of them first got past `test_super` and were caught only by Spike and the timer tests; `test_super` now has a check for each |
| Proof (Yosys SAT) | With `EN_S = 0` the core is the milestone-4 core (with the `mtval` fix above), for every input sequence: every register's next value, every output and every reset value correspond, the re-encoded privilege registers included. A difference planted on purpose makes it fail |
| Full regression | 31 of 31 parts in four configurations |

---

## 8. Step 5b: what was built and what it showed

Loads, stores and atomics are translated now (`rtl/core/dmmu.v`, in the core when `EN_S = 1`): an 8-entry data
TLB (the parameter `TLB_ENTRIES`), permission checks on every hit, and the two-level walker. Instruction fetches are
still physical; that is step 5c.

**What changed besides the new module**

| Where | Change | Why |
|---|---|---|
| Controller | Load and store page faults (causes 13 and 15); access faults found by the translation; the wait for the walker | As planned in section 3 |
| Execute's pipeline register | Takes the forwarded operands while execute waits | The older instructions drain meanwhile (section 3.4) |
| `riscv_module` | The walker shares the data port; the memory stage keeps the physical address of its access (`pa_m`), which atomics and a frozen access use | The SoC must only see physical addresses |
| SoC | It now tells what the data access being served is (RAM or device, read or write) from the request it took, not from the memory stage's signals | During a walk the memory stage is empty, while the walker's read is being served; and the memory stage's address is virtual now. For every other access the two give the same answer |
| Perfect-memory testbench | Serves data from the request port too, as the SoC does, and keeps its shadow memory by physical address | The same two reasons. All earlier programs give the same cycle counts as before |
| Testbench | Fails a run in which any data request goes to an address with nothing behind it | No access that faults may leave the core; the walker checks its entry addresses as well. A planted bug that read a page-table entry from nowhere showed that nothing else would notice |

**Results**

| Check | Result |
|---|---|
| `rv32si` | 6 of 6 now: `dirty` passes in all three memory modes and matches Spike |
| `test_vm` (new) | Passes; the same as Spike in all three memory modes. Most checks run in machine mode with MPRV, which translates loads and stores as in supervisor or user mode while fetches stay physical, plus short runs of real supervisor and user code on identity-mapped pages |
| Planted bugs | 21 of 21 that change behaviour are caught (first 17: three test gaps were closed and the empty-address check added). Four more turned out to change nothing a program can see: the entry address used during a walk, two cause-priority shortcuts that the cause order already covers, and a walk that sends one extra harmless read after an interrupt |
| Proof | With `EN_S = 0` the core is still the milestone-4 core |
| Earlier programs, official tests, random programs, Spike | All as before |

**Not covered yet:** an interrupt that arrives while a walk is running (still open after step 5c; see section 9).

---

## 9. Step 5c: instruction fetches, and the end of milestone 5

Instruction fetches are translated now. `rtl/core/mmu.v` replaced the data-only module of step 5b: two TLBs of the
same design (`rtl/core/tlb.v`, 8 entries each) and one walker for both.

**How a fetch is translated**

| Situation | What happens |
|---|---|
| The fetch address hits the instruction TLB | It goes to the L1I as a physical address in the same cycle. The `pcf` and `imem_addr` ports carry physical addresses, so the SoC needs no change |
| It hits, but the page forbids it (no X, A = 0, U wrong for the mode) | The instruction travels to decode with a fault bit, like a fetch from nowhere, and traps there with cause 12 and `mtval` = its PC |
| It misses | Fetch keeps asking for the same address and decode gets bubbles; the older instructions drain. The walker starts once execute holds no load or store; a load that reaches execute during the walk waits for it. A taken branch moves fetch on at once, and the walk for the old page is dropped |
| It is sent in a redirect cycle (trap, `mret`, `sret`, CSR write, `sfence.vma`) while paging is on | It was translated with the mode, `satp` and TLB of before, which change at that edge: it counts as a miss and goes out again one cycle later. Without this the first instruction of a trap handler was checked as a user fetch and trapped for ever |

**The official tests under virtual memory.** riscv-tests' `env/v` start-up code is a small kernel in C: it runs in
supervisor mode at the top 4 MB of the address space and pages the test, which runs in user mode, in on demand. It
needed three things here: a linker script that keeps the test out of the first page (`sim/riscv-tests/link_v.ld`),
three stand-in C headers (the toolchain has none; `sim/riscv-tests/libc/`), and testbenches with 512 KB for its page
pool. `sim/run.sh official` and `sim/run.sh spike` now have the rows `rv32ui+vm`, `rv32um+vm` and `rv32ua+vm`.

**Comparing with Spike under paging.** compare_trace.py used to treat a load from outside RAM as a device read and
leave its value out; with user programs at low virtual addresses that rule would have left out almost everything. The
testbench now marks each access that did not go to RAM, by its physical address, and only those are left out.

**Results**

| Check | Result |
|---|---|
| `rv32ui+vm`, `rv32um+vm`, `rv32ua+vm` | 42 of 43, 8 of 8, 10 of 10 in all three memory modes; `ma_data` fails as in every other version, and loops on Spike as well |
| Spike, every instruction | All programs and all official tests, plain, with the timer and under virtual memory: 4.6 million instructions and traps (135,000 of them traps), no difference |
| `test_vm` | New sections: instruction page faults and an access fault, and two page-boundary cases: a load that reaches execute during a fetch walk, a jump in the last word of a page whose next page is not mapped |
| Planted bugs, step 5c | 21 of 21 that change behaviour are caught (two first got past `test_vm`; the page-boundary section was added for them). Two change nothing a program can see: A is never 0 in a stored entry, and a walk for a page fetch has left only fills a valid entry |
| Planted bugs, steps 5a and 5b | Run again on the final design: all caught |
| Proof | With `EN_S = 0` the core is still the milestone-4 core |
| Linux without virtual memory | Still boots to the shell, in 378.9 million cycles. The dedicated Verilator program now runs at 1.24 million cycles per second (1.95 million before): the two TLB lookups are evaluated in every cycle |
| Full regression | 31 of 31 parts |

**Left open:** an interrupt that arrives while a walk runs is not tested on purpose, and random programs do not use
paging yet. Both are on the list for milestone 6, where Linux with virtual memory will exercise them anyway.
