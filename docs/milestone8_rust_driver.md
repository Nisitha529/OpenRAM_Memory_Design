# Milestones 8 and 9: The Accelerator's Linux Driver

**Written:** 2027-01-02
**Part of:** [ROADMAP.md](ROADMAP.md), software steps 5 and 6, accelerator steps 1 and 2
**Finished when:** (8) a Linux program gets correct results for random matrices of every size from 1 to 16; (9) the same
test passes with DMA while other programs run.

**Status: both finished.** Milestone 8 on 2027-01-01, milestone 9 on 2027-01-02 (section 4).

---

## 1. The idea

A program cannot touch the accelerator's registers itself: in Linux, only the kernel may. The driver is the piece of the
kernel that does it on the program's behalf. It is written in Rust, is loaded as a module, and gives programs a device
file, `/dev/matmul0`. A program opens that file and hands over a job with one system call (an `ioctl`): "here are A and
B, this is their size, put the product there".

What happens to a job:

| Step | Who | What |
|---|---|---|
| 1 | CPU | The driver copies A and B from the program into one page of memory that the accelerator can reach |
| 2 | Accelerator | It reads A and B from that page by DMA, multiplies, and writes C into the same page |
| 3 | CPU | The program sleeps meanwhile. The accelerator's interrupt wakes it up |
| 4 | CPU | The driver copies C from the page to the program |

From the start of step 2 to its end the page belongs to the accelerator, otherwise to the CPU. That is the ownership
rule of the coherent DMA ([accelerator_coherent_dma_proposal.md](accelerator_coherent_dma_proposal.md)), and the driver
keeps it for every program: no program can break it, because none can reach the page.

Milestone 8 asked only for polling (reading the status register until the job is done). The interrupt and the DMA of
milestone 9 were ready at the same time, so one driver does both. A program can choose the slower ways with a flag,
which the test uses to compare all four.

---

## 2. What the accelerator got for this

All of it is in `rtl/accel/matmul_accel.v`; its header describes every register.

| Requirement | What was added |
|---|---|
| ACC-1, ACC-2: interrupt | An enable bit, and a pending bit that software clears. The interrupt goes to source 2 of the interrupt controller |
| ACC-3: 32-bit addresses | Done with the coherent DMA |
| ACC-4: bad sizes | A size of 0 or above 16 is refused with an error bit, and nothing runs |
| ACC-5: stop | A bit that stops a running job within one memory access |
| ACC-6: version | An identification register ("MM", version 1.0), and a register with the array size, the largest matrix and the features |

Every job ends with "done" and with the interrupt, also a refused or a stopped one. So software that waits for a job
never waits in vain.

---

## 3. What was built

| File | What it is |
|---|---|
| `sw/linux/matmul/matmul_accel.rs` | The driver: finds the accelerator in the device tree, maps its registers, asks for the interrupt and the DMA page, and creates `/dev/matmul0` |
| `sw/linux/matmul/matmul_regs.rs` | The register code alone. It knows nothing about the kernel, so the same file also runs in the test without Linux |
| `sw/linux/matmul/matmul.h` | The interface for programs, in C |
| `sw/linux/matmul/matmul_test.c` | The test program of milestone 8 |
| `sw/linux/matmul/matmul_busy.sh` | The load test of milestone 9 |
| `sw/rust/src/bin/accel_test.rs` | The test without Linux: every size, in seconds instead of after a boot |
| `sw/linux/build_rust.sh` | Builds the kernel with the driver and both tests in its RAM disk |

**How the driver stays safe**

| Danger | What prevents it |
|---|---|
| Two programs start jobs at the same time | A lock is held from the first copy to the last; the second program waits |
| A program passes a wrong size, flag or address | Checked before the accelerator starts; the program gets an error |
| A job never ends | After one second the driver stops it and returns an error. If even the stop fails, the page is never used again, because the accelerator could still write to it |
| The driver is unloaded while a program uses it | The kernel refuses to unload it |
| The device is taken away while a program uses it | The running job ends first; later calls return "No such device" |

Three things are missing in the kernel's Rust library of 6.18, and the driver does them itself: a completion that can be
used again and has a time limit, holding the module while a file is open, and waking up from the interrupt handler with
it. Each place has a comment with the reason.

---

## 4. Results

### 4.1 Without Linux

`sim/run.sh rust-accel full`: 4,096 sizes in four ways, 16,392 products, none wrong; 8,196 interrupts; bad sizes, DMA to
addresses outside RAM and stopped jobs all behave as described. The accelerator's own unit test passes for 4 × 4, 8 × 8
and 16 × 16 arrays, and caught all 23 bugs planted in the hardware on purpose.

### 4.2 In Linux

| Test | Result |
|---|---|
| Milestone 8: `sim/run.sh linux-matmul` | **PASS.** Every size in all four modes: 16,388 products, none wrong; wrong sizes, flags and addresses refused; the driver loads and unloads cleanly. 1,475 million cycles, 29 minutes with the boot |
| Milestone 9: `sim/run.sh linux-matmul busy` | **PASS.** Every size by DMA with interrupts: 4,097 products, none wrong. Next to it, two more programs used the accelerator (44 quick tests), one read a 943 KB file and checked its checksum (5 times), and one copied and compared it (3 times), all without an error. 9,785 jobs and exactly 9,785 interrupts. 3,343 million cycles, 65 minutes |
| Unloading while a program has the device open, and while one runs jobs | Refused both times ("Resource temporarily unavailable") |
| Taking the device away in the middle of a test | `/dev/matmul0` and the interrupt disappear. The program gets "No such device" from the next job on; the kernel goes on |
| Giving it back | The device returns and its test passes |
| Earlier milestones on today's hardware | `linux-mmu` passes in exactly as many cycles as before the accelerator's changes (880,623,893); `linux-rust` passes (819 million) |

### 4.3 How long a job takes

The largest job, 16 × 16 × 16, in clock cycles. "Whole call" is what the program sees, with both copies; "start to end"
is the part between starting the accelerator and seeing it finished.

| Way | Whole call | Start to end |
|---|---|---|
| In software, in the program | about 116,000 | – |
| DMA, polling | 22,000 | 4,700 |
| DMA, interrupt (the default) | 39,000 to 55,000 | 22,000 to 37,000 |
| Registers, polling | 89,000 | 1,300 |
| Registers, interrupt | 97,000 | 9,000 |

Three runs of `matmul_test -q`, the best of 20 calls in each. Only the DMA with interrupts differed between the runs.

**What the numbers say**

- **DMA is the right way in Linux.** Every register access of the kernel costs about 70 cycles, and a job of this size
  needs about 1,000 of them. Without Linux the registers are faster than DMA, because such an access costs far less there.
- **Most of the time goes into copying,** not into multiplying. The array itself needs 385 cycles.
- **For jobs this small, polling is faster than the interrupt.** Going to sleep and waking up again costs more than the
  job itself. The interrupt is worth it when jobs take longer, as with the large matrices of accelerator step 4.
- **Linux's timer tick is expensive here.** It comes 250 times a second, which is every 40,000 cycles at 10 MHz, and
  each one takes about 16,000 cycles. A program that only computes gets 60 % of the CPU (measured by sampling a
  computing program for 210 million cycles). Calls longer than about 24,000 cycles always meet at least one tick.
- **The CPU can slow the DMA down, but not badly.** The CPU goes first at the L2. With the worst traffic that a test
  program could make, a job took 4,200 instead of 2,300 cycles. In Linux that is small next to the copying and the ticks.

---

## 5. How to run it

| Command | What it does |
|---|---|
| `sw/linux/build_rust.sh` | Builds the kernel, the driver and the tests (needs `sw/linux/build.sh mmu` once before) |
| `sim/run.sh rust-accel` | The test without Linux, seconds (`full`: every size, minutes) |
| `sim/run.sh linux-matmul` | Milestone 8 |
| `sim/run.sh linux-matmul busy` | Milestone 9 |

A Linux boot in the simulator takes about 14 minutes. The simulator can save its state at the shell prompt and go on from
there later (`--save` and `--restore`, see the top of `sim/harness/main.cpp`), which is how the small tests above ran.

---

## 6. Left open

| Item | Note |
|---|---|
| Polling as the default | A change of one line in the driver. Interrupts stay the default, because milestone 9 asks for them and larger jobs need them |
| Matrices without the copies | A program could get the page itself (`mmap`). That is worth it when matrices get larger |
| Fewer timer ticks | With `CONFIG_HZ_100` instead of 250, ticks would take about 16 % of the CPU instead of 40 %. One line in the kernel's settings; it changes the cycle counts of every Linux run, so it is a decision of its own |
| The chip | The accelerator and the SoC changed, so their layouts are out of date, and `sim/run.sh gl-accel` needs a new netlist |

**Next:** milestone 10, the out-of-order core.
