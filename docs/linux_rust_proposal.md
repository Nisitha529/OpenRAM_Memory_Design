# Linux on the SoC: Platform and Memory Decisions

**Updated:** 2026-12-16
**Part of:** [ROADMAP.md](ROADMAP.md), which has the milestones and the order of work
**Requirements:** `riscv_core_requirements.md`, kept in `MOODLE/Linux_kernel_development/`

This document explains three decisions behind the roadmap, with the measurements that support them.

1. Stay 32-bit.
2. Run Linux in a simulator first, and stay free to use an Altera or a Xilinx board later.
3. Make the L1 data cache write-through.

**About Rust:** the Linux kernel is written in C. Newer versions can also include drivers written in Rust. The goal is
Linux on our core, with a Rust driver for the matmul accelerator.

---

## 1. 32-bit, not 64-bit

An earlier version of this document recommended 64-bit, because Linux supports Rust on RISC-V only there. The
requirements document solves that with a small kernel patch, so the core can stay as it is.

| | 32-bit (chosen) | 64-bit |
|---|---|---|
| Core | Stays RV32IM; only Linux features are added | Registers, datapath, multiplier, divider and caches all have to be widened first |
| Rust in the kernel | Needs our own patch. Only Rust's core library has been built with it so far. | Supported officially |
| Virtual memory | Sv32, two-level page tables | Sv39, three-level page tables |
| Limit for driver code | No `/` or `%` on 64-bit numbers | None |

**The risk is the patch, not the hardware.** Milestone 7 tests it in QEMU without needing our core, so do it early. If it
fails, the Rust register code can be linked into a small C driver.

---

## 2. Where Linux runs

### 2.1 The simulator first

Measured on the laptop with the whole SoC on 2026-12-16:

| | Icarus | Verilator | FPGA at 50 MHz |
|---|---|---|---|
| Clock cycles per second | 16,400 | **2,360,000** | 50,000,000 |
| A 90-million-cycle boot | 1.5 hours | **38 seconds** | 2 seconds |
| A 500-million-cycle boot | 8.5 hours | **3.5 minutes** | 10 seconds |

- Verilator and Icarus give the same output and the same cycle counts on all six test programs.
- The Verilator figure is for a small dedicated program. With the normal testbench (`sim/run.sh`) it is about 1.25 million.
- Other open RISC-V cores report about 30 and 90 million cycles for a Linux boot. They do more work per cycle, so
  expect more here.

| Tool | Runs our hardware? | Use it for |
|---|---|---|
| QEMU | No. It imitates a RISC-V computer in software. | The kernel, OpenSBI and the Rust patch, before the core is ready |
| Spike | No | Checking the core, one instruction at a time |
| **Verilator** | **Yes** | **The main platform, up to full Linux and the driver** |
| Icarus | Yes | Short tests. It shows values that were never set. |
| FPGA board | Yes | Optional: a live demo, real devices, long runs |

The sky130 chip cannot run Linux: it has no path to 64 MB of memory.

### 2.2 Staying free to switch between Altera and Xilinx

The RTL contains no vendor parts. The same files, unchanged, were tried on both:

| | Zynq-7020 (Xilinx) | DE2-115, Cyclone IV E (Altera) |
|---|---|---|
| How it was checked | Full place and route in Vivado 2020.2 | Estimate with Yosys; Quartus is not installed |
| Logic | 8,006 LUTs (15 %) | 32,000 to 50,000 logic elements (28 to 44 %) |
| Memory blocks | 12 (9 %) | 43 (10 %) |
| Multipliers | 68 (31 %) | 68 (26 %) |
| Clock | **50 MHz met**, 3.1 ns to spare | Not measured |

To keep it that way, everything that depends on the board goes into one thin layer. The simulator is simply another board.

| Part | Simulator | DE2-115 | Xilinx board |
|---|---|---|---|
| Main memory | A simple model | SDRAM chips; a controller can be written in plain Verilog | DDR3 with the vendor's controller; on a Zynq, through the ARM side |
| Clock | From the test program | PLL | PLL or MMCM |
| Console | The terminal | RS-232 port | USB serial |
| Pins and timing | None | `.qsf`, `.sdc` | `.xdc` |
| Tool | Verilator (installed) | Quartus Lite (free, not installed) | Vivado (installed) |

Three rules keep the core and the SoC portable:

- One standard memory port between the SoC and the board layer.
- Block RAM and multipliers written as plain Verilog, never as vendor parts.
- No clock generation inside the SoC.

**The DE2-115** is a good Linux board: 128 MB of simple SDRAM, a serial port and an SD card slot. LiteX, an open-source SoC
builder, already supports it. It is an older, slower chip, though, and its memory cannot hold Linux and a 4096 × 4096
matmul at the same time.

---

## 3. The L1 data cache becomes write-through

### 3.1 The problem

Today's L1D is **write-back**: a stored value can stay in the L1D for a long time before the L2 sees it. Three other
readers look only at the L2, so they can read old data:

- **instruction fetch**, when a program has just written new code (`fence.i`);
- **the page-table walker**, when Linux has just changed a page table;
- **the accelerator's DMA**, when a program has just prepared its matrices.

Today, software flushes the L1D before a job and empties it afterwards. Under Linux that is dangerous: emptying the cache
also throws away data another program has just written.

With a **write-through** L1D, every store goes to the L2 at once. The L2 is always up to date, and emptying the L1D never
loses anything.

### 3.2 What was tested

The cache generator, OpenCache, has a write-through option. It was tried in a scratch copy of the SoC:

| Experiment | Result |
|---|---|
| Swap in the write-through L1D, nothing else | **4 of 6 programs hang** (explained below) |
| The same, with one fix in the SoC | All 6 pass, at the same speed: 843,602 cycles on the accelerator test, against 844,490 today |
| Accelerator test without any software flush or emptying, when hardware empties the L1D at the end of the job | Passes. With today's L1D it fails. |
| A program that rewrites its own code, with the L1I emptied by a pulse on its reset | Passes. Without the pulse it fails. |
| 4 KB L1 caches, a 64 KB L2 and 64 MB of address space | All pass. Only configuration numbers and address widths change. |

### 3.3 The trap to avoid

While the core is frozen, the SoC keeps sending the memory stage's access again. With a write-back cache that is harmless.
With write-through, each repeat goes to the L2 again. If the core is frozen because it is waiting for an *instruction*, the
repeated store wins the L2 every time, and the instruction never arrives. The system hangs.

**The fix:** once a store has been answered, do not send it again.

### 3.4 What to build

Steps 1 to 3 are built (2026-12-22, milestone 2).


1. Set the L1D to write-through and regenerate it. Its tags become one bit narrower, and it loses its flush input.
2. Stop the SoC from re-sending an answered store.
3. For `fence.i`: pulse the L1I's reset, drop any fetch in flight, and fetch again.
4. At the end of an accelerator job: empty the L1D, then report the job as done.
5. For the page-table walker: give it its own port on the L2.

The requirements document expected stores to need a small buffer to stay fast. With these programs they do not, so leave
it out unless Linux shows a slowdown.

---

## 4. How Linux uses the accelerator

| Driver version | How data moves | How it knows the job is done | Hardware needed |
|---|---|---|---|
| First (milestone 8) | The driver copies matrices through the registers | It reads the status register | None |
| Second (milestone 9) | The accelerator reads and writes memory itself | An interrupt | Coherent DMA, a clearable interrupt, full 32-bit addresses |

- **No special instruction.** An instruction that waits for the job would also block the timer interrupt, so Linux could
  not switch programs.
- **Several programs may share the accelerator.** The driver runs one job at a time, and cannot assume that the matrices
  from an earlier job are still loaded.
- **Large matrices need memory reserved at boot,** because DMA needs one unbroken block of physical memory.
