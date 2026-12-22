# Traps, atomics and the timer path — how the current core works

**Scope:** this explains the RTL in `main` at commit `9f3bf8f` (2026-12-21).  
**Status at that commit:**

- **Traps: implemented** (milestone 1).
- **Atomics: implemented** (the A-extension part of milestone 2).
- **A timer interrupt: not implemented yet.** The core has counters, but it has no
  timer device, no interrupt inputs and no interrupt-taking logic. The roadmap has
  this as the next piece of milestone 2. Section 5 explains exactly what exists,
  what is missing and where the planned timer would connect.

The most important design idea is:

> **The memory stage (M) is the commit point.** Faults are found earlier, but their
> architectural effect happens in M. Traps, `mret`, CSR writes and the multi-cycle
> atomic operations all take effect only there. Older instructions are already past
> M; younger instructions are discarded and fetched again.

That one choice buys precise exceptions with very little bookkeeping in a 5-stage
in-order pipeline. It also gives the future out-of-order core a natural place to put
its reorder-buffer commit logic.

---

## 1. Where everything lives

The original pipeline is:

```
   IF  ──►  ID  ──►  EX  ──►  MEM  ──►  WB
   fetch   decode   execute   memory    write back
                         │
                         ├── trap detection (end of EX)
                         ├── trap/CSR/mret/atomic commit (MEM)
                         └── memory request for the next cycle
```

New files/logic added around it:

| Part | File | What it does |
|---|---|---|
| Instruction legality, exception detection, commit control | `rtl/core/controller.v` | Decides if an instruction is legal; combines alignment/CSR faults; generates `exc_e`, `trap_m`, `redirect`, `retire`, `csr_we`. |
| Tolerant pipeline registers | `rtl/core/c_id_iex.v`, `c_iex_im.v`, `c_im_iw.v`, `iex_imem.v`, `imem_iw.v`, `if_id.v`, `id_iex.v` | Carry `valid`, exception cause, `mtval`, `mret`, CSR address, atomic flags down the pipeline. |
| CSR state | `rtl/core/csr.v` | Machine-mode CSRs, trap entry state, `mret`, counters. |
| Trap address/data calculation | `rtl/core/datapath.v` | Alignment checks, `mtval` selection, CSR read/write data path, redirect PC. |
| Atomics | `rtl/core/atomic.v` | `lr.w`, `sc.w` and `amo*.w` state machine between MEM and memory. |
| Glue between core and memory | `rtl/core/riscv_module.v` | Holds the pipeline while an atomic is busy; muxes the data request. |
| Core/SOC boundary | `rtl/soc/riscv_soc.v` | Free-running cycle counter at `0x4001_0004` (not an interrupt timer). |

There is no separate "trap unit" or "interrupt controller" module. The checks are
spread over decode, execute and the M-stage commit logic. `csr.v` holds the state
that traps read and write.

---

## 2. Trap design

### 2.1 The pipeline has a "flag, then act" split

Anything that can fault is noticed as early as possible:

- **Decode** notices illegal encodings, `ecall`, `ebreak` and the system
  instructions.
- **Execute** notices misaligned addresses, misaligned taken branches/jumps and
  accesses to non-existent or read-only CSRs.
- **Memory** is where the fault is *taken*: `mepc`, `mcause`, `mtval` and
  `mstatus` are written, the PC is sent to `mtvec`, and everything younger is
  flushed.

Why wait until M? Because all older instructions have already reached WB or are in
WB, so they cannot be undone. The faulty instruction has not written a register or
memory yet (its write enable was suppressed when it was in EX), and everything
younger can be thrown away. This is what makes the traps precise: the architectural
state is exactly "all instructions before the fault".

The important signals in `controller.v` are:

```text
exce_d / causee        decode found a fault (illegal, ecall, ebreak)
exc_e / cause_e        execute found a fault (or passed the decode fault on)
trap_m                 MEM holds a faulting instruction
trap_now               take that trap this cycle (only if not frozen)
redirect               trap, mret or a CSR write commits this cycle
commit_m / retire      the MEM instruction commits / instret increments
```

`trap_m` is simply `validm & excm`. `trap_now` is `trap_m & ~freeze`, so a cache
stall freezes the trap too. It is never taken twice.

### 2.2 What traps, and where it is detected

The core implements machine-mode traps only. At this commit it has no interrupts,
access faults, page faults or privilege checks.

| Cause | Exception | Where it is found | `mtval` |
|---:|---|---|---|
| 0 | Instruction address misaligned | EX: a taken branch/jump target has bit 1 set | the target |
| 2 | Illegal instruction | ID: decoder legality table; EX: bad CSR access | the instruction bits |
| 3 | Breakpoint | ID: `ebreak` | 0 |
| 4 | Load address misaligned | EX: `lb/lh/lw/lbu/lhu` and `lr.w` | the address |
| 6 | Store/AMO address misaligned | EX: `sb/sh/sw`, `sc.w` and `amo*.w` | the address |
| 11 | Environment call from M-mode | ID: `ecall` | 0 |

Details worth knowing:

- **Legality is a real table, not just "unknown opcode".** `controller.v` checks the
  opcode, `funct3`, `funct7`, shift amount, extension parameters (`EN_M`, `EN_A`,
  `EN_S`) and the exact encodings of system instructions. `misa` in `csr.v` is built
  from the same parameters, so the decoder and the advertised ISA cannot disagree.
- **System instructions** `ecall`, `ebreak`, `mret`, `wfi`, `fence` and `fence.i`
  are legal. `ecall` and `ebreak` trap. `mret` commits in M. `wfi`, `fence` and
  `fence.i` currently do nothing: there is no sleep mode, no write-through/order
  machinery and no L1I invalidation yet. That is why the official `fence_i` test
  still fails.
- **CSR instructions** are legal if the CSR address exists. A write to the read-only
  range (CSR address bits 11:10 = 11) traps. Whether a CSR instruction counts as a
  write follows the spec: `csrrw`/`csrrwi` always write; `csrrs`/`csrrc`/immediate
  forms write only if the register/immediate operand is not `x0`/0. A plain read of
  a read-only CSR is therefore fine. A read or write of an unimplemented CSR traps.
- **Misaligned data accesses** are checked from the address and the access size.
  Byte accesses never misalign; half-words check bit 0; words check bits 1:0.
  Loads use cause 4. Stores, `sc.w` and `amo*.w` use cause 6. `lr.w` is load-like.
- **Branch/jump targets** are checked only if the branch is taken or the jump is
  executed. An untaken branch with a misaligned target does not trap. `jalr`
  clears bit 0 of its target, as the ISA requires, so bit 1 is what remains to
  check.
- **Priority in EX** if more than one fault applies: decode faults first, then bad
  CSR, then jump-target misalignment, then load misalignment, then store
  misalignment. In practice one instruction cannot normally trigger several at once.
- **No access-fault detection.** Any aligned address that is not memory eventually
  wraps inside the small cache window; it does not trap yet. That is roadmap step 4.

### 2.3 How the fault moves through the pipeline

The exception information is carried like any other pipeline control:

```
ID/EX  : exce, causee, mret, CSR write flag, CSR address
EX/MEM : excm, causem, mretm, csrwm, plus xdatam (mtval or CSR write value)
```

When the instruction is in EX:

1. The controller computes `exc_e`.
2. All side-effect controls of that instruction are forced off before they enter
   the EX/MEM register: `regwrite`, `memwrite`, `resultsrc`, `mret`, CSR write and
   the atomic flags are gated with `~exc_e`.
3. The store data/load request is also suppressed (`memreade`/`memwritee` are gated
   by `~exc_e` and `~redirect`). This blocks the classic "store behind a trap"
   leak.
4. The `mtval` value (`tvale`) is selected from the instruction bits, address,
   branch target or zero and travels in the same register that otherwise carries a
   CSR write value (`xdatam`).

When the instruction reaches MEM:

1. `trap_m` is asserted.
2. `redirect` is asserted for this one cycle (if not frozen). The PC is redirected
   to `mtvec`.
3. The younger stages (IF/ID, ID/EX, EX/MEM) are cleared. The instruction in WB
   finishes; it is older and was already committed.
4. `csr.v` records `mepc = PC of the trapping instruction`, `mcause`, `mtval`,
   sets `mstatus.MPIE = MIE` and clears `mstatus.MIE`.
5. `instret` is not incremented for the trapping instruction. Its register write
   and memory access never happen.

`mepc` is made from `pcplus4m - 4`: the M-stage pipeline register carries PC+4, so
subtracting one instruction length recovers the faulting PC.

### 2.4 Redirect and refetch rules

`redirect` in `controller.v` is:

```text
redirect = ~freeze & (trap_m | mret_m | (validm & csrwm))
```

So three things cause a redirect:

| Event | Target PC | Why refetch |
|---|---|---|
| Trap | `mtvec` | start the handler |
| `mret` | `mepc` | return to the interrupted program |
| CSR write (`csrwm`) | `pcplus4m` | the next instruction must see the new CSR value |

A CSR write redirects **even though the next instruction is still in the pipeline**.
The design deliberately throws away the younger instructions and fetches them again
from `pc+4`. That is simpler and safer than trying to forward CSR state, and it
means a CSR read immediately after a CSR write cannot use a stale value. The cost
is a few flushed cycles per CSR write, which is acceptable for Linux boot and
handlers.

The same redirect mechanism handles `mret`: the return target and `mstatus` change
in the same cycle, so the instruction after `mret` is refetched.

The pipeline holds everything while a cache or atomic is busy (`freeze`/`hold`).
A trap, `mret` or CSR write is qualified with `~freeze`, so it never takes effect
mid-stall. This prevents double-writing trap state and double-issuing accesses.

### 2.5 CSR file and trap state

`rtl/core/csr.v` implements the machine-mode CSRs. The main ones:

| CSR | Address | Implemented as |
|---|---:|---|
| `mstatus` | `0x300` | `MIE` (bit 3), `MPIE` (bit 7); `MPP` reads 11 (machine only) |
| `misa` | `0x301` | derived from `DATA_WIDTH`, `EN_M/A/S/U`; writes ignored |
| `mie` | `0x304` | `MSIE`, `MTIE`, `MEIE` bits stored; no interrupt effect yet |
| `mtvec` | `0x305` | direct-mode handler address, 4-byte aligned |
| `mscratch` | `0x340` | free register |
| `mepc` | `0x341` | trap return PC, forced to 4-byte alignment |
| `mcause` | `0x342` | interrupt bit + 4-bit cause |
| `mtval` | `0x343` | fault address / instruction / target |
| `mip` | `0x344` | reads 0: pending interrupts are not built |
| `mcycle`/`cycle` | `0xB00`/`0xC00` | 64-bit cycle counter, low word; `cycle` is read-only alias |
| `mcycleh`/`cycleh` | `0xB80`/`0xC80` | high word on RV32 |
| `minstret`/`instret` | `0xB02`/`0xC02` | retired-instruction counter |
| `minstreth`/`instreth` | `0xB82`/`0xC82` | high word on RV32 |
| `mvendorid`/`marchid`/`mimpid`/`mconfigptr` | `0xF11`/`0xF12`/`0xF13`/`0xF15` | read 0 |
| `mhartid` | `0xF14` | parameter `HART_ID` |

How a CSR instruction executes:

1. **Read in EX.** The CSR address comes from the instruction immediate
   (`immexte[11:0]`). `csr.v` gives a combinational read value and an `exists`
   flag. The read value enters the ALU through the `alusrcb = 11` path, so it
   behaves like an ordinary ALU result and can be forwarded.
2. **Compute in EX.** `csrrw` writes the new value directly; `csrrs`/`csrrc` (and
   their immediate forms) combine the old read value with `rs1` or the 5-bit
   immediate. This computed value is carried down the pipeline in `xdatam`.
3. **Write in MEM.** Only at commit does `csr_we` update the selected register.
   The CSR write uses the same commit point as traps and `mret`.

Trap entry in `csr.v`:

- `mepc <= epc` (the PC of the trapping instruction)
- `mcause <= {0, cause}`; the interrupt bit is currently always 0
- `mtval <= tval`
- `MPIE <= MIE`; `MIE <= 0`

`mret` does the reverse: `MIE <= MPIE`; `MPIE <= 1`. It does not change privilege
because only machine mode exists. `mret` also does not itself redirect; the
controller's `redirect` does.

Alignment rules: `mtvec` and `mepc` store bits `[WIDTH-1:2]` and append `00`.
`mtvec` is direct mode only; the two mode bits are not implemented. `tval` is
unrestricted.

### 2.6 Counters and `misa`

The cycle counter is a 64-bit counter that increments every clock. Software can
write `mcycle`/`mcycleh`; reading `cycle`/`mcycle` returns the same value, but
`cycle` is read-only. The instruction counter increments only when an instruction
commits without trapping (`retire = commit_m & ~freeze`). A trap is not counted;
bubbles are not counted.

A CSR read of `minstret` includes the instruction currently committing in M
(`instret_now = instret_q + commit_m`). That makes the value the reader sees equal
to "instructions before the reader", which is what the spec expects. A write to
`minstret` replaces the counter for that cycle instead of adding one.

### 2.7 The six trap rules and why they matter

The design follows six rules written down for this pipeline:

1. **Find every fault by the end of EX.** This is the decode legality table plus the
   EX alignment/CSR checks.
2. **Take it in MEM.** Older instructions are finished; the faulty one and all
   younger ones are dropped.
3. **Block a store (or load request) behind an older trap.** EX requests are gated
   by `~exc_e` and `~redirect`, so a request cannot escape in the same cycle an
   older instruction commits a trap.
4. **Attach an interrupt to the instruction in EX, before its request leaves.**
   This is the rule the future timer interrupt will use. It is not implemented yet.
5. **Refetch after state changes.** Traps, `mret` and CSR writes redirect and clear
   the younger stages, so no instruction can execute against stale CSR or trap
   state.
6. **A trap cancels a running divide.** `muldiv` receives `cancel = redirect`; the
   divider is stopped and the instruction is dropped. The handler returns to the
   correct PC, so the divide is executed again if needed.

Rules 3 and 6 are easy to miss in a simple core: the data request comes out of EX
one cycle before the instruction reaches the commit point, and a divide can still
be running when a younger fault is discovered. Blocking the request and cancelling
the divider are what keep the "trap is precise" guarantee real.

For the future out-of-order core, these rules correspond to commit-time checks:
traps, CSR writes, fences and atomics happen at the reorder-buffer head; stores and
device accesses do not leave before commit; atomics do not run speculatively.
The current in-order implementation is the reference behavior to match.

### 2.8 What the tests check

- `sw/test_trap.S` checks each cause, `mepc`, `mtval`, `mstatus` across trap/`mret`,
  a store behind a trap, a multiply/divide behind a trap, a cancelled divide that
  reruns, and `instret` not counting the trapping instruction.
- `sim/tb_params.v` checks CSR read/write masks, all 4,096 CSR addresses, traps for
  missing CSRs, counters and every extension-flag combination.
- The official `rv32mi` suite passes 14 of 16 tests; the two failures are
  `breakpoint` and `pmpaddr`, which test optional debug/protection features that
  this core deliberately omits.
- `sim/compare_trace.py` compares every committed instruction (PC, register write,
  memory access, trap cause/PC/`mtval`) with Spike. The only expected differences
  are missing optional features and open spec choices such as `mcycle` values.

---

## 3. Atomic design

### 3.1 Why atomics sit in the memory stage

An atomic read-modify-write does three things: read a word, compute a new value,
write the word back. The cache interface here is synchronous: a request issued from
EX is answered in M. A normal load is therefore already a two-step operation
(request from EX, data in M).

The atomic unit (`rtl/core/atomic.v`) is inserted **after** the core's M stage and
**before** the memory interface. It turns one core-visible instruction into a small
sequence of memory requests:

```
normal load :  EX request ──► MEM data ──► WB
amo*.w      :  EX request ──► MEM READ ──► CALC ──► WRITE ──► WB
lr.w        :  EX request ──► MEM read + remember address ──► WB
sc.w (hit)  :              MEM request write ──► WRITE ──► WB
sc.w (miss) :              MEM fail (no request) ──► WB
```

This placement is intentional:

- **Atomicity without a new bus protocol.** The atomic is serialized in the same M
  stage as every other memory access. There is no second memory port and no special
  cache command.
- **It is at the commit point.** The instruction can only start its read after it
  has reached M. It cannot be speculative. A trap or `mret` in M is already handled
  before or after the atomic, never inside it (the pipeline is held during the
  atomic, and redirects are suppressed while held).
- **A cache miss is handled by the existing freeze.** While the cache does not
  answer, the atomic state machine holds its request and the whole pipeline stays
  frozen. When the cache answers, the atomic continues. There is no separate miss
  path.
- **The read and the write use the existing data cache port.** The only change at
  the SoC boundary is the request mux in `riscv_module.v`.

The data request selection in `riscv_module.v` is worth reading:

```text
dreq_we/re : if cache freeze -> repeat the MEM-stage request
             else if atomic busy -> the atomic's store request (or no read)
             else -> the EX-stage instruction's request for the next cycle
dreq_addr/data/mask : MEM-stage values while held, otherwise EX-stage values
```

`hold = freeze | atomic_busy` is fed to the core as its freeze input, so all
pipeline registers hold while an atomic needs another cycle.

### 3.2 The atomic state machine

`atomic.v` has three states for the AMO path:

| State | What it means | Memory action | Next |
|---|---|---|---|
| `S_READ` | Read the old word | read request; capture `readdatam` into `old` | `S_CALC` |
| `S_CALC` | Compute the new value | request the store for the next cycle | `S_WRITE` |
| `S_WRITE` | Store completes | store request is on the bus; `busy` drops | `S_READ` |

`busy` is high in `S_READ` and `S_CALC` for an AMO, so the core is held for two
extra cycles. The result returned to the core is always the **old** value (`old`):
that is what `rd` receives. The new value goes to memory.

The arithmetic is a simple mux on the instruction's `funct5` field:

| `funct5` | Operation |
|---|---|
| `00001` | swap |
| `00000` | add |
| `00100` | xor |
| `01100` | and |
| `01000` | or |
| `10000` / `10100` | min / max, signed |
| `11000` / `11100` | minu / maxu, unsigned |

All operations wrap modulo 2^32 where appropriate. The `old` and `rs2` values are
registers captured in M, so the path "cache read data -> ALU -> cache write data"
is split across cycles. That is also a timing choice: it keeps the cache read path
out of the atomic compute and the cache write path.

`lr.w` and `sc.w` use the same memory interface but mostly bypass the three-state
AMO loop:

- **`lr.w`**: behaves like an ordinary load. In M it records
  `resv_valid = 1` and `resv_addr = address[31:2]`. It does not hold the pipeline.
- **`sc.w` with a matching reservation**: holds the pipeline for one extra cycle,
  requests the store, writes `rd = 0` (success after the store has been issued),
  and clears the reservation.
- **`sc.w` without a matching reservation**: no memory request, `rd = 1` (failure),
  and clears the reservation. The reservation is cleared even when the store fails.
- **`sc.w` to a different word than the reservation**: fails and clears the
  reservation. The reservation is per word, not per cache line.
- **A trap** clears the reservation. Ordinary stores do **not** clear it. `mret`
  and CSR writes do not clear it either.

The "clear on every `sc.w` and every trap" policy matches Spike's behavior and is
allowed by the ISA. Linux depends on at least the trap case: a context switch
should not leave a stale reservation that makes a later `sc.w` succeed. Because this
core is single-hart and completes memory operations one at a time, `aq`/`rl` bits
need no extra work. There is also no cache-line locking: with one hart and no DMA
interfering, holding the pipeline for two cycles is enough to make the read and
write appear atomic to software.

### 3.3 The core-side interface and hazards

`maindec.v` treats an atomic as a load for result selection (`resultsrc = 01`) and
computes its address as `rs1 + 0`. The controller marks `lr.w`/`sc.w`/`amo*.w`
separately so that:

- the load-use interlock covers atomics (their result arrives like a load's),
- `lr.w` counts as a load for misalignment (cause 4),
- `sc.w` and `amo*.w` count as store-class for misalignment (cause 6),
- `sc.w` does not issue a normal read request.

The atomic's address and source operand are forwarded normally through EX. The
store data is `rs2`, aligned into byte lanes by the existing store-alignment logic.
For atomics the relevant size is always a word, so the mask is all four bytes. The
result path is the existing load result path: the old value is captured into the
M/W register and selected by `resultsrc = 01`.

Ordering follows the pipeline:

- A store in front of an AMO reaches memory before it because all accesses go
  through the same M stage and the pipeline is in order.
- A younger load sees the AMO's write because the AMO's store is issued before the
  pipeline is released and the younger load is only in M one cycle later.
- An AMO between two divides works because the divide unit is in EX and the atomic
  holds the pipeline; the divide is cancelled/resumed by the normal pipeline rules.

Two limitations to keep in mind:

1. **The accelerator's DMA can run while an atomic is in progress.** The DMA works
   at L2, below the core's L1D. This core does not lock the bus or invalidate the
   atomic's cache line. The current rule is "software must not use atomics on
   accelerator buffers"; coherent DMA is milestone 9 work.
2. **Only `.w` atomics exist.** `lr.d`/`sc.d`/`amo*.d` are not built because the
   core is RV32. An `EN_A = 0` build makes all atomic encodings illegal and removes
   the atomic unit.

For an out-of-order core, atomics should be issued only at or near commit and must
not be speculated. The load-store queue and cache-coherency mechanism would need to
hold the line or use a bus lock. The current implementation is the behavioral
reference.

### 3.4 What the tests check

`sw/test_atomic.S` covers:

- all nine `amo*.w` operations on values where signed/unsigned/overflow differ,
- forwarding of address, operand and result; neighbors (store/AMO/load on one word),
- atomics on lines that collide in L1D and L2,
- `lr.w`/`sc.w` success, failure, wrong address, second `sc.w`, stores in between,
  traps in between, and a counting loop,
- misaligned atomics (load cause 4 for `lr`, store cause 6 for the rest),
- an atomic behind a trapping instruction having no effect,
- an atomic counting as one instruction.

The official `rv32ua` suite passes 10 of 10, including through the real caches.
Random programs with atomics are also compared against Spike.

---

## 4. How traps, atomics and the memory system cooperate

A useful way to see the whole thing is as three filters around the M stage:

```
           EX                         M (commit)                  memory
   ┌───────────────┐         ┌──────────────────────┐      ┌────────────┐
   │ find faults   │────────►│ trap/CSR/mret commit │─────►│ L1D / MMIO │
   │ CSRs read     │         │ atomic FSM           │      │            │
   │ A request     │         │ result/hold control  │◄─────│ read data  │
   └───────────────┘         └──────────────────────┘      └────────────┘
```

- **Freeze** (L1I miss, L1D miss, MMIO latency, atomic busy) stops all pipeline
  registers. This guarantees that a single instruction is not counted, trapped or
  written twice while waiting.
- **Redirect** (trap, `mret`, CSR write) is only allowed when not frozen. It drops
  younger instructions and restarts fetch from the appropriate PC.
- **Atomic busy** is piped into the same `freeze` / hold network. The atomic module
  uses the external cache `freeze` separately so it can tell "the cache has not
  answered yet" from "I still have work to do".
- **Memory requests from EX** are suppressed on a fault or redirect. This is what
  makes "the instruction after a trap has no effect" true even though, in a
  pipelined machine, it was already in EX that cycle.

For the future OOO core, this structure maps to:

| In-order piece | OOO equivalent |
|---|---|
| M stage commit point | Reorder-buffer head / commit stage |
| `exce`, `trap_m` | Exception recorded in the ROB entry; taken at commit |
| `redirect` | Flush/squash from commit; redirect PC |
| request gating in EX | Store buffer / load queue; stores and device reads only after commit |
| atomic FSM holding M | Atomic at commit with cache/bus lock; no speculative atomics |
| divider cancel | Cancel signal to all execution units |

The design deliberately keeps the commit-time state changes and "younger work has
no effect" properties explicit, so the OOO core can reuse the same architecture
model.

---

## 5. Timer: what exists today, and what is still missing

**Correction for this checkout:** the timer interrupt is **not implemented** at
commit `9f3bf8f`. The roadmap entry is titled "Atomics and timer", but only the
atomic part is done. The core has `mcycle`/`cycle` and `instret` counters, and the
SoC has a separate `CYCLES` register, but none of these is a timer interrupt. There
is no CLINT-compatible device and no interrupt input on the core.

### 5.1 What exists now

| Feature | Where | Behavior |
|---|---|---|
| `mcycle`/`cycle`, `mcycleh`/`cycleh` | `csr.v` | 64-bit free-running clock-cycle counter. `mcycle` is writable; `cycle` is read-only. Increments every cycle, including stalled cycles. |
| `minstret`/`instret`, high halves | `csr.v` | Counts committed instructions, not cycles; traps and bubbles not counted; writable. |
| `CYCLES` MMIO | `riscv_soc.v` at `0x4001_0004` | A separate 32-bit free-running cycle counter read through the uncached SYSCTRL path. Used for performance timing, not interrupts. |
| `mie` | `csr.v` | Stores `MSIE`, `MTIE`, `MEIE`, but nothing generates pending bits yet. |
| `mip` | `csr.v` | Reads 0. No pending-interrupt inputs. |
| `mstatus.MIE`/`MPIE` | `csr.v` | Stored and saved/restored by trap and `mret`, but `MIE` does not gate any interrupt yet. |
| `mcause` interrupt bit | `csr.v` | The top bit is stored in `cause_int`, but trap entry always clears it (exceptions only). |
| `time`/`timeh` | absent | Access traps as an illegal CSR. The requirements permit trapping instead of implementing them, because OpenSBI can emulate `time`. |

### 5.2 What is missing

- No CLINT (or any timer) module in `rtl/`.
- No `mtime`, `mtimecmp` or `msip` registers.
- No timer interrupt request wire into `riscv_module` or `riscv_soc`.
- No logic in the core to choose between pending interrupts, check `mie` and
  `mstatus.MIE`, and take an interrupt.
- No way for `mip` to read the timer/software/external pending bits.
- No interrupt cause (`0x80000007` for machine timer) generation.
- No `time` CSR. It currently traps, which is acceptable for now.
- No test that runs the suites while a timer interrupts.
- `wfi` is a no-op. There is no idle state or wakeup path.
- `fence.i` is a legal no-op; there is no way to empty the L1I.
- The workspace docs, not the RTL, still mark this milestone as incomplete.

### 5.3 The planned direction (not implemented)

This is what the roadmap/requirements call for; it is described here so the existing
hooks make sense.

1. **A CLINT-compatible timer block** (device, not core):
   - memory-mapped at `0x0200_0000`,
   - `msip` at offset `0x0`,
   - `mtimecmp` at `0x4000`,
   - `mtime` at `0xBFF8`,
   - `mtime` increments at the timer clock (the device-tree timebase is 10 MHz in
     the requirements),
   - `mtime >= mtimecmp` raises the machine timer interrupt (MTIP).
   The requirements require software (Linux/OpenSBI) to use the standard CLINT
   register layout, so the timer is a SoC device rather than a CSR in the core.

2. **Core interrupt inputs**: the core needs pending-bit inputs (at least timer,
   software and external, matching the three `mie` bits already implemented).
   `csr.v` would make `mip` reflect them.

3. **Taking an interrupt**: this reuses the trap machinery but with a different
   trigger. The ISA priority is external > software > timer. An interrupt is
   eligible when `mip` has a pending bit whose `mie` bit is set and
   `mstatus.MIE = 1` (with delegation later). It is taken **between instructions**,
   as rule 4 says: the instruction in M finishes, the instruction in EX is the one
   to return to (`mepc` points at it), and its access request must be suppressed.
   The handler sees `mcause` with the interrupt bit set and the appropriate code
   (7 for machine timer, 3 software, 11 external). Trap entry clears `MIE` and
   sets `MPIE`; `mret` restores it.

4. **`time`/`timeh`**: later, these can read the timer's `mtime` (or keep trapping
   so OpenSBI emulates them; the requirements allow either). This is listed as a
   milestone-6 item.

5. **Tests**: a timer interrupt every few hundred cycles while the existing suites
   run, plus checking that the interrupted instruction restarts correctly and that
   no instruction gets side effects twice. This is exactly why the trap rules gate
   requests and cancel the divide.

Because the core only handles exceptions at commit now, interrupt implementation
has to be careful about two things this code already deals with for traps:

- An interrupt must not be taken in the middle of the atomic three-state sequence.
  The atomic holds the pipeline; the interrupt should be accepted only when the
  atomic is finished.
- An interrupt attached to an EX instruction must prevent that instruction's memory
  request from leaving. The request gating used for `exc_e` is the natural place
  to add the interrupt condition.

---

## 6. Why this is the right preparation for Linux

Linux needs more than "a trap happens":

- It needs **precise exceptions** so a fault in one process can be reported and
  handled without corrupting memory or registers. The commit-point design provides
  that.
- It needs **CSR writes and `mret` to be immediately visible**, because context
  switching and trap handlers rely on `mepc`/`mstatus`/`mtvec` changes taking effect
  at the next instruction. The redirect/refetch rule provides that.
- It needs **atomics that are atomic at commit**, because futexes and kernel locks
  use `lr.w`/`sc.w` and AMO instructions. Holding the pipeline at M and clearing
  reservations on traps gives correct single-hart behavior.
- It needs **timer interrupts**, which are still the next piece. The existing
  `mie`/`mstatus` fields, `mcause` interrupt bit and trap rules are the landing
  points for that work.
- It will later need **supervisor mode and virtual memory**; once those exist,
  those same trap/CSR mechanisms must gain delegation and page-fault causes. The
  current code intentionally leaves those out and traps on unsupported CSRs like
  `stvec`/`satp`.

The systolic array is a separate hardware block in the SoC. The core-side feature
that matters for it is not the trap/atomic logic itself, but the fact that DMA and
atomics are not coherent yet; the roadmap addresses that when the accelerator gets
an interrupt and a driver.

---

## 7. One-page summary

- **Traps**: faults found in ID/EX, carried with the instruction, taken in M.
  Trap entry writes `mepc`/`mcause`/`mtval`/`mstatus`, redirects to `mtvec`, flushes
  younger work, blocks any EX memory request, and does not count the trapping
  instruction. `mret` and CSR writes also commit in M and redirect/refetch.
- **CSRs**: a small machine-mode register file with a full legality check. Reads in
  EX, writes in M. CSR writes cause refetch so the next instruction sees new state.
  Counters count committed instructions, not bubbles or traps.
- **Atomics**: an FSM between M and memory. AMO does read -> compute -> write while
  holding the pipeline; returns the old value. `lr.w` sets a one-word reservation;
  `sc.w` only stores if the reservation matches, clears it on every completion and
  on every trap, and returns 0/1 success. They are non-speculative and serialized at
  commit. Only `.w` is built; DMA is not locked out.
- **Timer**: not built. `mcycle`/`cycle` and the SoC `CYCLES` register are counters,
  not an interrupt timer. There is no CLINT, no interrupt input, no `mip` pending
  logic and no `time` CSR. The roadmap's next milestone is exactly this timer and
  interrupt work, followed by `fence.i`.
