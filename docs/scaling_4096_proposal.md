# Scaling the Accelerator to 4096 × 4096 Matrices: Proposal

**Status:** proposal
**Date:** 2026-12-02
**Builds on:**
- [fp16_accelerator_design.md](fp16_accelerator_design.md): fp16 inputs, exact accumulation, fp32 results
- [low_power_proposal.md](low_power_proposal.md): power savings for the same accelerator
- *ADS SoC Project – Matrix Multiplication* (EN4020 Group 4 report): the original design this
  accelerator came from

**Where this fits** (added 2026-12-16, see [ROADMAP.md](ROADMAP.md), section 3.4):

- These are steps 4 and 5 of the accelerator path, after the Linux driver works with DMA (milestone 9).
  That milestone already brings full 32-bit DMA addresses (§4.3).
- **The direct path to memory (§4.5) needs one more rule under Linux.** The L2 is write-back, so it can
  hold values the CPU has written but memory has not received yet. A path that skips the L2 would read
  old data. Either check the L2 first, or keep the matrices in a memory area the CPU never caches.
- A full-size job has 128 MiB of data, so the simulated memory must grow well beyond the 64 MB that
  Linux needs. Under Linux, that memory has to be reserved at boot.
- Full-size simulation is now realistic (§4.6): the SoC runs in Verilator at 1.25 to 2.4 million cycles
  per second.

---

## 1. Summary

A 4096 × 4096 product is **68.7 billion multiply-adds** on **128 MiB of data**. Today the
accelerator handles at most 16 × 16, and the whole SoC can address only 256 KB.

1. **The block method in the Group 4 report is the right idea.** Our accelerator already uses half
   of it: it splits the *output* into 8 × 8 tiles. For 4096 we need the other half too: splitting
   the *inner* dimension K and adding the block products. The best place to add them is **inside the
   PE**: just don't clear the accumulator between blocks.
2. **The array itself is fast enough.** If it never waited for data, the 8 × 8 array at today's 35 ns
   clock would finish 4096 × 4096 in about **38 seconds**, busy 98 % of the time.
3. **Memory is what stops us.** The data needs about 500 times today's address space. Feeding the
   array needs about **32 bytes per cycle**; today's memory path delivers about **1.7**. At that rate
   the job would take **12–23 minutes** instead of 38 seconds.
4. So the work splits into three parts:
   - **make it work:** split K, widen the size and address registers, give the DMA a direct path to
     memory;
   - **make it flow:** double buffering, packed data, bursts;
   - **make it fast:** keep data on chip and reuse it, which needs real SRAM.

---

## 2. The job in numbers

| Quantity | 4096 × 4096 × 4096 | Today's limit |
|---|---|---|
| Multiply-adds | 68.7 × 10⁹ | 4,096 (16 × 16 × 16) |
| Matrix A, B (fp16) | 32 MiB each | — |
| Matrix C (fp32) | 64 MiB | — |
| Total data | 128 MiB | 256 KB address space |
| Output tiles on the 8 × 8 array | 262,144 | 4 |
| Cycles per tile (clear + feed + copy-out) | 4,177 | 96 |
| Total cycles, if data always arrives in time | 1.1 × 10⁹ | 385 |
| Time at 35 ns, compute only | **38 s** | 13.5 µs |
| Array busy (share of PE cycles doing useful work) | 98 % | 17 % |

**The copy-out cost shrinks with K.** It takes about 66 cycles per tile. That is two-thirds of a tile
today (K = 16), but under 2 % at K = 4096. Long inner dimensions are where a systolic array is most
efficient.

---

## 3. Thoughts on the block method in the Group 4 report

### 3.1 What the report does

The report splits each matrix into blocks and builds each block of C from a sum of block products.
With 8 × 8 matrices split into 4 × 4 quarters:

| Block of C | Computed as |
|---|---|
| C1 (top left) | A1·B1 + A2·B3 |
| C2 (top right) | A1·B2 + A2·B4 |
| C3 (bottom left) | A3·B1 + A4·B3 |
| C4 (bottom right) | A3·B2 + A4·B4 |

This is **block (tiled) matrix multiplication**. It is exact (blocking only regroups the same
multiply-adds) and works for any size. Every large matrix accelerator, from TPUs to GPU tensor
cores, works this way: a small fixed array computes a big matrix one block at a time.

### 3.2 What our accelerator already does, and what is missing

| Part of the block method | Report | Our accelerator today |
|---|---|---|
| Split the output into tiles (C1, C2, …) | yes | **yes**: the hardware loops over 8 × 8 output tiles |
| Split the inner dimension (the "+ A2·B3" part) | yes | **no**: the whole of K must fit in the buffers (K ≤ 16) |
| Sizes that aren't a multiple of the array | separate 4 × 4 and 8 × 8 arrays, plus a selector | **one array**, with zeros fed outside the matrix |
| Rectangular matrices | square only (4, 8, 16) | any M × K × P up to 16 |

**The missing piece for 4096 is splitting K.**

### 3.3 Where the "+" should happen

The report computes the quarters of C and sends them to the result memory. It doesn't say clearly
whether A1·B1 and A2·B3 are added inside the array or afterwards. For our design the choice matters a
lot:

| Option | How it works | Cost |
|---|---|---|
| **Inside the PE (recommended)** | feed A1/B1 and then A2/B3 into the same PEs **without clearing** the accumulators | no extra hardware, memory traffic or rounding; the sum stays exact |
| Afterwards | write each block product out, read it back and add | extra memory traffic for every block, plus one extra rounding per block in floating point (the exact-result guarantee is lost) |

Our array is **output-stationary**: each PE keeps one C element for the whole computation. So the
first option comes for free. Streaming all 512 blocks of K through without a clear gives each PE the
complete 4096-term dot product. It is rounded once, on the way out.

### 3.4 Two parts of the report I would not copy

- **Two arrays of different sizes with a selector (4 × 4 and 8 × 8).** On an FPGA this avoids
  padding time. In an ASIC, a second array costs real area. Our single array already handles small
  and odd sizes by feeding zeros, and the only cost is idle PEs, which clock gating makes almost free
  ([low_power_proposal.md](low_power_proposal.md)).
- **Two arrays in parallel.** This doubles compute, but it also doubles the data the arrays need
  every cycle. Memory is already our bottleneck, so a second array would mostly wait. Revisit this
  only after the memory system is fixed.

### 3.5 What the report had that our SoC lacks

The report ran on a Zynq, with **DDR memory and an AXI DMA** feeding the arrays. Its 16 × 16 limit
came from FPGA resources, not memory. For 4096, the memory side is exactly what our SoC is missing
(§4.5).

---

## 4. What has to change for 4096 × 4096

### 4.1 Split K and keep adding in the PE

- **What changes:** the sequencer feeds K in chunks of, for example, 256 values. It clears a tile's
  accumulators only before the first chunk, and copies the results out only after the last one.
- **Accumulator width:** 80 bits + log₂(4096) + 1 sign bit = **93 bits** (89 bits covers only
  K ≤ 256). The fp16 design document already treats the width as a parameter.
- **Precision:** at K = 4096 the exact design matters even more. In a check of 60 dot products of
  length 4096 (random values around ±1), an fp32 accumulator rounded after every add gave the wrong
  fp32 answer in **95 %** of cases, up to **312 ulp** off. The exact accumulator is always correctly
  rounded.

### 4.2 Buffers become chunk buffers, used in turn

- **What changes:** the buffers no longer hold whole matrices, only the current chunk of A rows and B
  columns.
- **Double buffering:** use two sets. While the array works on one chunk, the DMA fills the other
  ("ping-pong" buffering). Loading and computing then overlap, instead of loading first and computing
  afterwards as today.
- **Size:** with chunks of 256 values, one A chunk (8 × 256) plus one B chunk (256 × 8) is 8 KiB of
  fp16. Double-buffered, that is 16 KiB.
- **A catch:** a bigger or smaller chunk doesn't change how many bytes per cycle the array needs. It
  only changes how often the buffers swap. The bandwidth need falls only through *reuse* (§5.1).

### 4.3 Size, address and stride registers

| Register | Today | For 4096 |
|---|---|---|
| Matrix sizes M, K, P | 5 bits each, packed in one register (≤ 16) | 13 bits each (≤ 4096), so separate registers |
| Base addresses of A, B, C | 28-bit line address: full 32-bit addresses, since 2026-12-30 (14 bits, 256 KB, before) | enough already (at least 23 bits, 128 MiB) |
| **Row pitch** of A, B, C (new) | — | the distance in memory from one row to the next |

**Why row pitch is needed:** a block of a large matrix is not one contiguous piece of memory. In a
4096-wide fp16 matrix, the next row of a block starts 8 KiB further on. A row-pitch register lets the
DMA fetch a block row by row (a "2-D" transfer). It also lets software multiply a sub-matrix of a
larger one without copying it.

### 4.4 Who runs the loops

There are three loops: over output rows (i), output columns (j) and the inner dimension (k).

| Option | Description | Assessment |
|---|---|---|
| Software runs every loop | the CPU starts one small job per tile and chunk | 262,144 × 16 jobs; today's set-up, cache flush and invalidate per job would cost more than the computing |
| **Hardware runs all three loops (recommended)** | one job describes the whole product (sizes, bases, pitches); the sequencer loops over i, j and k | extends today's sequencer, which already loops over i and j |
| Mixed | hardware loops over k and j; software loops over i | a fallback if the full loop control turns out too large |

### 4.5 The memory system (the hard part)

| Issue | Today | Needed for 4096 |
|---|---|---|
| **Capacity** | 256 KB address space; the external port has 13 address bits | 128 MiB of data, so external DRAM; at least 27-bit byte addresses (22 bits on a 32-byte-line port) |
| **Path** | the DMA goes through the 2 KB L2, with the lowest priority | streamed data has no reuse in a cache, and would only push the CPU's data out of the L2; give the DMA its own path to external memory, with burst transfers |
| **Bandwidth** | about 1.7 bytes/cycle (measured: 256 lines moved in about 2,380 cycles) | 32 bytes/cycle for the 8 × 8 array without reuse (914 MB/s at 35 ns): about 19× more |
| **Pins** | the external port is a 256-bit simulation interface (over 500 signals) | a real chip needs a narrow, fast memory interface (e.g. a HyperRAM or LPDDR controller) or a host link that streams blocks in and out; that interface's bandwidth sets the speed |
| **CPU access** | the CPU's caches cover 256 KB | for the CPU to prepare or check large matrices, the caches must be regenerated with a wider address; otherwise a host prepares the data |

**Effect of bandwidth on run time** (the 8 × 8 array at 35 ns):

| Memory path | Time for 4096 × 4096 |
|---|---|
| Today's rate, fp16 stored one per 32-bit word | ≈ 23 min |
| Today's rate, fp16 packed two per word | ≈ 12 min |
| Fast enough to keep the array busy (32 bytes/cycle) | ≈ 38 s |

### 4.6 Verification at this size

A full 4096 × 4096 simulation is over a billion cycles, far too long for an event-driven simulator.
Instead:

1. **Test the mechanisms at small but awkward sizes:**
   - K split into several chunks, including a final partial chunk;
   - sizes that aren't multiples of 8;
   - non-zero row pitches and sub-matrices;
   - back-to-back jobs.
2. **Prove the accumulator width:** run one output tile with K = 4096, using worst-case magnitudes.
3. **Use Verilator** (`SIM=verilator sim/run.sh`) for medium sizes, such as 256 × 256.
4. **Run the full size in Verilator too, once memory keeps up.** The job is then about 1.1 billion cycles:
   roughly 8 to 15 minutes at today's simulation speed, and longer for a bigger design. Compare the
   result against a reference computed on a PC. An FPGA is optional.

---

## 5. Ways to improve the systolic array

### 5.1 Reuse data on chip: the biggest lever

How much data the array needs per cycle depends on how many output values stay on chip while K is
streamed:

| Scheme | Kept on chip | Operand traffic for 4096³ | Bandwidth needed (8 × 8 array) |
|---|---|---|---|
| Stream both operands for each 8 × 8 tile | chunk buffers only (16 KiB) | 32 GiB | 32 B/cycle |
| Keep 8 rows of A for a whole row of tiles | 64 KiB of A, plus B chunks | 16 GiB | 16 B/cycle |
| Keep a 64 × 64 block of C as partial sums | ≈ 47 KiB of partial sums, plus 128 KiB of chunks | 4 GiB | **4 B/cycle** |

**The rule:** the bigger the block of outputs held on chip, the more each loaded value is reused, and
the less bandwidth is needed.

**The catch:** these memories are far too large for flip-flops. Today's 2.25 KiB of buffers already
take about 0.75 mm². 64 KiB in flip-flops would take about 21 mm², more than the whole chip. They
need **SRAM macros**, which brings back the open problems:
- the OpenRAM sky130 macros had DRC/LVS errors;
- the planned move to FreePDK45 is meant to provide working SRAM.

The 64 × 64 scheme also needs PEs that can *load* a partial sum back in, not only clear to zero, so
that an output tile can resume where it stopped.

### 5.2 Other improvements

| Improvement | What it gives | Cost / when |
|---|---|---|
| **Split K and keep adding in the PE** (§4.1) | any K, exact results | **required** for 4096 |
| **Double-buffered chunks** (§4.2) | loading overlaps computing | required for speed |
| **Packed fp16 and bursts** | half the bytes per value; fewer requests | phase 2 of the fp16 design |
| **Overlap copy-out with compute** | hides the 66-cycle copy-out | big gain for small matrices (copy-out is 2/3 of a tile at K = 16), negligible at K = 4096 |
| **A faster accelerator clock** | the PE's fastest path is 9.3 ns, so the accelerator could run at about 15 ns while the CPU stays at 35 ns: 4096³ in ≈ 16 s | needs its own clock domain and safe crossings at the bus and DMA; the bytes per second needed double (≈ 2.1 GB/s) |
| **A bigger array (16 × 16)** | 4096³ in ≈ 10 s at 35 ns | 4× the PEs (≈ 3.6 mm² in sky130); 64 B/cycle of operands |
| **SRAM banks for the buffers** | big buffers that still deliver all 16 operands each cycle | one bank per array row and per array column |
| **Power features** ([low_power_proposal.md](low_power_proposal.md)) | clock gating, zero skipping, tile skipping, weight reuse | same as in that proposal |

### 5.3 Keep the output-stationary dataflow

There are other ways to organize a systolic array, such as *weight-stationary* (the TPU style), where
each PE holds a weight and partial sums flow through the array. For one large product with our exact
accumulators, output-stationary is the better fit:

- **The wide accumulators never move.** The 93-bit partial sums stay inside the PEs for the whole of
  K. In weight-stationary designs they would travel between PEs every cycle.
- **Each C value leaves the array once,** already complete and rounded once.
- **The blocking in §3 maps onto it directly:** stream K, don't clear, copy out at the end.

---

## 6. Recommended plan

| Phase | Work | Result |
|---|---|---|
| 0 | fp16 PE and converter (step 1 of the fp16 design) | the exact PE everything else builds on |
| **A: make it work** | split K with no clear between chunks; 93-bit accumulator; 13-bit sizes; wider bases; row pitches; hardware loops over i, j and k; a DMA path to memory that bypasses the L2 | correct results for any size up to 4096; speed limited by memory |
| **B: make it flow** | double-buffered chunks; packed fp16; burst DMA | approaches the memory interface's limit |
| **C: make it fast** | SRAM scratchpads for data reuse (after working SRAM macros or FreePDK45); partial-sum load and unload in the PE | bandwidth need falls from 32 to 4–16 B/cycle |
| **D: more compute** | faster accelerator clock, or a 16 × 16 array | 16 s or 10 s instead of 38 s, if memory keeps up |

**System-level decision needed early:** where the 128 MiB lives and how it reaches the chip
(external DRAM controller, or a host streaming blocks). This decides how fast the whole thing can
ever be. Spend phase C and D effort only after the answer is known.

---

## 7. How the figures were obtained

- **Cycle and time figures:** from the accelerator's cycle formula (clear + feed + copy-out per
  tile, +1 cycle for the fp32 converter stage), the 35 ns clock, and N = 8 or 16.
- **Today's data rate:** the measured 16 × 16 job in `test_matmul`. 2,768 cycles total, of which 385
  are compute; 256 lines of 16 bytes were moved in the remaining ≈ 2,380 cycles, including the cache
  flush and invalidate.
- **Traffic and bandwidth:** standard blocking arithmetic. Operand traffic = 2·M·K·P × (bytes per
  value) / (output block side). The bandwidth needed is 64 multiply-adds per cycle divided by the
  reuse of each value.
- **Precision at K = 4096:** 60 random dot products, compared with exact rational arithmetic in
  Python.
- **Area figures:** from the fp16 PE synthesis (14,250 µm² per PE) and the current buffer area in the
  README.
- **The block method:** from the EN4020 Group 4 report, *ADS SoC Project – Matrix Multiplication*.
