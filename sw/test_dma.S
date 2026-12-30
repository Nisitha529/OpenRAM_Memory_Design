// test_dma.S - coherent accelerator DMA (docs/accelerator_coherent_dma_proposal.md), on the
// cached SoC only, with 1 MB of RAM modelled (MEM_BITS = 20: the buffers sit above 256 KB).
//
// No software flush or invalidate anywhere: after every job the program reads C straight away.
// A is s times the 4x4 identity and B[k][j] = 4k + j - 6, so C = s * B: element e of C (row-major)
// is the 64-bit value s * (e - 6).
//   checks 1-3   a job, with stale markers of C in the L1D: C must hold the new results, STATUS
//                done and no error, BASE_A reads back its full 32-bit address
//   checks 4-5   buffer reuse: C was just read (cached); a second job (s = 2) on the same C
//   checks 6-8   bystander: a line that only shares an L1D row with C is still a hit after a job
//                (timed with the SYSCTRL cycle counter against a measured hit and a measured miss)
//   checks 9-10  BASE_A outside RAM: the reads are refused (zeros), STATUS shows the error
//   checks 11-13 C runs off the end of RAM: its first line is written, the rest refused, and RAM
//                where those lines would land without the guard (the code at 0x8000_0000) unchanged
//   check 14     the next job clears the error
// Perf slots: [0] hit time, [1] miss time, [2] bystander time after the job, [3] cycles of one job.
#include "common.h"

#define HI        (RAM_BASE + 0x80000)          // buffers, above the first 256 KB
#define A_BASE    (HI + 0x0000)                 // int32 A[4][4]
#define B_BASE    (HI + 0x0100)                 // int32 B[4][4]
#define C_BASE    (HI + 0x0200)                 // int64 C[4][4]: 128 bytes, 8 lines
#define X_ADDR    (C_BASE + 0x1000)             // bystander: same L1D row as C's first line
#define Y_ADDR    (C_BASE + 0x2040)             // a line nothing has touched (for the miss time)
#define END_LINE  0x83fffff0                    // the last line of RAM
#define CODE_COPY (HI + 0x4000)                 // copy of the first 7 lines at 0x8000_0000
#define PERF_BASE (RAM_BASE + 0x3ff10)
#define ACC       0x40000000                    // matmul_accel registers
#define SYS       0x40010000                    // SYSCTRL: maintenance (0), cycle counter (4)
#define MARKER    0xdeadbeef

  .section .text.init
  .globl _start
_start:
  li   s5, SYS
  li   s8, ACC
  li   s9, PERF_BASE

  // ---- checks 1-3: one job, stale markers of C in the L1D ----
  li   a0, 1
  jal  ra, fill_a
  jal  ra, fill_b
  jal  ra, mark_c                 // C's lines now in the L1D, holding markers
  li   a0, A_BASE
  li   a1, B_BASE
  li   a2, C_BASE
  jal  ra, run_job
  sw   a1, 12(s9)                 // Perf[3]: cycles of one 4x4 job
  li   gp, 1
  li   t6, 2                      // STATUS: done, no error, not busy
  bne  a0, t6, fail
  li   a0, 1
  li   gp, 2
  jal  ra, check_c
  lw   t0, 12(s8)                 // BASE_A reads back all 32 bits
  CHECK t0, A_BASE, 3

  // ---- checks 4-5: buffer reuse (C is cached now: check_c just read it) ----
  li   a0, 2
  jal  ra, fill_a
  li   a0, A_BASE
  li   a1, B_BASE
  li   a2, C_BASE
  jal  ra, run_job
  li   gp, 4
  li   t6, 2
  bne  a0, t6, fail
  li   a0, 2
  li   gp, 5
  jal  ra, check_c

  // ---- checks 6-8: a bystander line in C's L1D row stays cached ----
  li   a0, 1
  jal  ra, fill_a
  li   a0, X_ADDR
  jal  ra, time_load              // X into the L1D (and the timing code into the L1I)
  li   a0, X_ADDR
  jal  ra, time_load
  mv   s6, a0                     // hit time
  li   a0, Y_ADDR
  jal  ra, time_load
  mv   s7, a0                     // miss time
  sw   s6, 0(s9)
  sw   s7, 4(s9)
  li   gp, 6
  bgeu s6, s7, fail               // the method must tell a hit from a miss
  li   a0, A_BASE
  li   a1, B_BASE
  li   a2, C_BASE
  jal  ra, run_job                // writes C's first line: same row as X, other tag
  li   a0, B_BASE                 // the timing code back into the L1I (B is in another L1D row)
  jal  ra, time_load
  li   a0, X_ADDR
  jal  ra, time_load
  sw   a0, 8(s9)
  li   gp, 7
  bne  a0, s6, fail               // X must still be a hit
  li   a0, 1
  li   gp, 8
  jal  ra, check_c

  // ---- checks 9-10: BASE_A outside RAM ----
  jal  ra, mark_c
  li   a0, 0x90000000             // nothing there: every read of A is refused
  li   a1, B_BASE
  li   a2, C_BASE
  jal  ra, run_job
  li   gp, 9
  li   t6, 6                      // STATUS: error and done
  bne  a0, t6, fail
  li   gp, 10                     // A read as zeros: C must be all zero
  li   t0, C_BASE
  li   t1, 32
1:lw   t2, 0(t0)
  bnez t2, fail
  addi t0, t0, 4
  addi t1, t1, -1
  bnez t1, 1b

  // ---- checks 11-13: C runs off the end of RAM ----
  li   t0, RAM_BASE               // copy what the refused lines would hit without the guard:
  li   t1, CODE_COPY              // RAM from 0x8000_0000 (line address bits 21:0 = 0, 1, ...)
  li   t2, 28
1:lw   t3, 0(t0)
  sw   t3, 0(t1)
  addi t0, t0, 4
  addi t1, t1, 4
  addi t2, t2, -1
  bnez t2, 1b
  li   t0, END_LINE
  li   t1, MARKER
  sw   t1, 0(t0)
  sw   t1, 4(t0)
  sw   t1, 8(t0)
  sw   t1, 12(t0)
  li   a0, A_BASE
  li   a1, B_BASE
  li   a2, END_LINE               // C[0][0], C[0][1] in RAM; the other 7 lines beyond it
  jal  ra, run_job
  li   gp, 11
  li   t6, 6
  bne  a0, t6, fail
  li   t0, END_LINE               // the first line holds C[0][0] = -6, C[0][1] = -5
  lw   t1, 0(t0)
  CHECK t1, -6, 12
  lw   t1, 4(t0)
  CHECK t1, -1, 12
  lw   t1, 8(t0)
  CHECK t1, -5, 12
  lw   t1, 12(t0)
  CHECK t1, -1, 12
  li   t0, 2                      // compare the copy with RAM below the L1D: empty the L1D first
  sw   t0, 0(s5)
2:lw   t0, 0(s5)
  bnez t0, 2b
  li   gp, 13
  li   t0, RAM_BASE
  li   t1, CODE_COPY
  li   t2, 28
1:lw   t3, 0(t0)
  lw   t4, 0(t1)
  bne  t3, t4, fail
  addi t0, t0, 4
  addi t1, t1, 4
  addi t2, t2, -1
  bnez t2, 1b

  // ---- check 14: the next job clears the error ----
  li   a0, A_BASE
  li   a1, B_BASE
  li   a2, C_BASE
  jal  ra, run_job
  li   gp, 14
  li   t6, 2
  bne  a0, t6, fail
  li   a0, 1
  jal  ra, check_c
  j    pass

// ---------------------------------------------------------------------------
// run_job(a0 = BASE_A, a1 = BASE_B, a2 = BASE_C): a 4x4x4 DMA job, polled until done.
// Returns a0 = STATUS, a1 = cycles from the start to done. Uses t0-t2.
// ---------------------------------------------------------------------------
run_job:
  sw   a0, 12(s8)                 // BASE_A
  sw   a1, 16(s8)                 // BASE_B
  sw   a2, 20(s8)                 // BASE_C
  li   t0, 0x00040404             // DIMS: P = 4, K = 4, M = 4
  sw   t0, 8(s8)
  lw   t1, 4(s5)                  // start cycle
  li   t0, 3                      // start a DMA job
  sw   t0, 0(s8)
1:lw   a0, 4(s8)                  // poll STATUS.done
  andi t0, a0, 2
  beqz t0, 1b
  lw   t2, 4(s5)
  sub  a1, t2, t1
  ret

// ---------------------------------------------------------------------------
// fill_a(a0 = s): A = s * identity.  fill_b: B[k][j] = 4k + j - 6.  mark_c: C = markers.
// ---------------------------------------------------------------------------
fill_a:
  li   t0, A_BASE
  li   t1, 0                      // element index e = 4i + k
1:andi t2, t1, 3                  // k
  srli t3, t1, 2                  // i
  li   t4, 0
  bne  t2, t3, 2f
  mv   t4, a0
2:sw   t4, 0(t0)
  addi t0, t0, 4
  addi t1, t1, 1
  li   t2, 16
  bne  t1, t2, 1b
  ret

fill_b:
  li   t0, B_BASE
  li   t1, 0                      // e = 4k + j
1:addi t2, t1, -6
  sw   t2, 0(t0)
  addi t0, t0, 4
  addi t1, t1, 1
  li   t2, 16
  bne  t1, t2, 1b
  ret

mark_c:
  li   t0, C_BASE
  li   t1, 32                     // 16 elements of 8 bytes
  li   t2, MARKER
1:sw   t2, 0(t0)
  addi t0, t0, 4
  addi t1, t1, -1
  bnez t1, 1b
  ret

// ---------------------------------------------------------------------------
// check_c(a0 = s): C[e] must be the 64-bit value s * (e - 6); jumps to fail (check gp) if not.
// ---------------------------------------------------------------------------
check_c:
  li   t0, C_BASE
  li   t1, 0
1:addi t2, t1, -6
  mul  t2, t2, a0                 // low word
  srai t3, t2, 31                 // high word: the sign
  lw   t4, 0(t0)
  bne  t4, t2, fail
  lw   t4, 4(t0)
  bne  t4, t3, fail
  addi t0, t0, 8
  addi t1, t1, 1
  li   t2, 16
  bne  t1, t2, 1b
  ret

// ---------------------------------------------------------------------------
// time_load(a0 = address): a0 = cycles between two reads of the cycle counter around one load.
// The three instructions share one 16-byte line. The callers run it once before the call that
// counts, so its lines are in the L1I and no fetch miss falls between the two counter reads.
// ---------------------------------------------------------------------------
  .balign 16
time_load:
  lw   t1, 4(s5)
  lw   t2, 0(a0)
  lw   t3, 4(s5)
  nop
  nop
  nop
  nop
  nop
  sub  a0, t3, t1
  ret

  TEST_END
