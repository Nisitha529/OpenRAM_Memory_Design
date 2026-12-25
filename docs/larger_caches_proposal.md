# Proposal: Larger Caches for Linux (Memory Step 5)

**Written:** 2026-12-25
**Part of:** [ROADMAP.md](ROADMAP.md), memory step 5 (MEM-4, recommended for milestone 6)
**Decision needed:** whether to build it, and how it relates to the chip

---

## 1. Why now

Full Linux (milestone 6) boots, but slowly. Measured on the dedicated Verilator program, booting OpenSBI and Linux
with virtual memory to a shell:

| Measure | Today's caches | Perfect memory (testbench, one cycle per access) |
|---|---|---|
| Cycles until the kernel starts `/init` | 340 million | 100 million |
| Cycles per instruction over the whole boot | 3.2 | about 1.2 (estimate from the line above) |
| Share of cycles the pipeline waits for a cache | 57 % | 0 % |

Most of the waiting comes from copying: unpacking the 2 MB RAM disk alone takes about 250 million cycles, because
with 512-byte L1 caches and a 2 KB L2 nearly every access misses. Each boot takes about ten minutes of simulation;
the milestone asks for ten in a row, and every later milestone boots Linux again.

## 2. What the caches are today

| Cache | Size | Organisation | Memory arrays in simulation and on the sky130 chip |
|---|---|---|---|
| L1I | 512 bytes | Direct-mapped, 16-byte lines | Flip-flops (`rtl/mem_ff`) |
| L1D | 512 bytes | Direct-mapped, 16-byte lines, write-through | Flip-flops |
| L2 | 2 KB | 2-way, 32-byte lines, write-back | Flip-flops |

The 0.35 µm track (`SRAM_TECH=scn4m_subm`) uses OpenRAM macros of the same sizes.

## 3. Proposal

Two cache configurations, chosen when the caches are generated:

| Configuration | L1I | L1D | L2 | Used by |
|---|---|---|---|---|
| Chip (today, unchanged) | 512 bytes | 512 bytes | 2 KB | The sky130 chip, the 0.35 µm macros, the regression's `scn4m_subm` and `sky130` runs |
| Linux (new) | 4 KB | 4 KB | 64 KB, 2-way | Simulation of Linux (the dedicated Verilator program), and an FPGA later |

- OpenCache generates both from the same three configuration files with a different `total_size`; the experiment of
  2026-12-16 built and passed the larger set once (4 KB L1s, a 64 KB 2-way L2, 64 MB of addressing).
- In simulation the larger arrays are plain flip-flop models, so no OpenRAM run is needed for them.
- The regression would run the core programs on both configurations; Linux boots would use the larger one.
- The chip is not touched: 72 KB of flip-flops would not fit on it, and its macros stay as they are. The FreePDK45
  plan (with OpenRAM macros that pass DRC) is where larger caches could reach silicon.

**Expected gain:** most of the 57 % of waiting cycles. A first estimate is a boot of 250 to 350 million cycles
instead of 700 million, so three to four minutes instead of ten.

## 4. Cost and risks

| Item | Effort or risk |
|---|---|
| Generating the caches | OpenCache inside the Nix environment, as before; the result is new RTL for three caches |
| Two configurations side by side | A switch in `sim/run.sh` and the harness build; the generated files of each kept apart |
| Tags and timing | The larger caches have shorter tags and more index bits; the SoC's address slicing (24-bit word addresses) stays the same |
| A bug that only one configuration shows | Both run the full set of programs and Spike comparisons |

## 5. Questions for you

1. Build the Linux configuration now, or after milestone 6 is closed with today's caches?
2. Keep the chip configuration exactly as it is (my recommendation), or also plan larger caches for the chip?
