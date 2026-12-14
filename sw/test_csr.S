// test_csr.S - read-only CSRs: cycle, instret (+ high words, m-mode aliases),
// mhartid; unknown CSRs read 0; writes are ignored; ecall / ebreak do nothing.
//
// instret: the difference of two reads counts the first reading instruction
// and every instruction between the two reads (see csr.v). Each block below
// starts with two plain instructions, so the ones in memory and writeback at
// the first read are real instructions, and ends with two plain instructions
// for the same reason at the second read. Bubbles must not be counted:
//   - two instructions flushed by a taken branch
//   - the load-use bubble after a load and after a multiply
//   - the 33 bubbles a divide sends into the memory stage
// cycle depends on cache misses, so it is checked against ranges, and the
// registers holding cycle values (s4 - s7) are cleared before the end: the
// final registers must match between the ideal and the cached run.
#include "common.h"

#define BUF   0x20000

// fail unless lo <= reg <= hi (unsigned)
.macro CHECK_RANGE reg, lo, hi, num
  li   gp, \num
  li   t6, \lo
  bltu \reg, t6, fail
  li   t6, \hi
  bltu t6, \reg, fail
.endm

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   t0, 0x12345678
  sw   t0, 0(s3)

  // ---- 1. mhartid, unknown CSR, forwarding of a CSR value ----
  csrr a0, mhartid
  CHECK a0, 0, 1
  csrr a0, mhartid
  addi a1, a0, 7               // CSR value used by the next instruction
  CHECK a1, 7, 2
  li   gp, 3
  csrr a0, mhartid
  bne  a0, x0, fail            // ... and by the branch comparator
  csrr a0, 0x7c0               // not implemented: reads 0
  CHECK a0, 0, 4
  csrrsi a0, mhartid, 5        // immediate forms read too
  CHECK a0, 0, 5

  // ---- 2. cycle ----
  rdcycle s4
  rdcycle s5
  sub  s6, s5, s4
  CHECK_RANGE s6, 1, 64, 6     // consecutive reads: 1 apart without cache misses
  rdcycleh s4                  // the run is far shorter than 2^32 cycles
  CHECK s4, 0, 7
  rdcycle s4
  csrr s5, mcycle              // m-mode alias of cycle
  sub  s6, s5, s4
  CHECK_RANGE s6, 1, 64, 8
  li   s0, 1000000007
  li   s1, 12345
  rdcycle s4
  div  a3, s0, s1              // 33 cycles in execute
  rdcycle s5
  sub  s6, s5, s4
  CHECK_RANGE s6, 34, 160, 9
  li   t0, 0xffff
  rdcycle s4
  csrrs s5, cycle, t0          // a write attempt: ignored, still reads
  csrrw x0, mcycle, t0         // a pure write: ignored
  rdcycle s7
  sub  s6, s5, s4
  CHECK_RANGE s6, 1, 64, 10
  sub  s6, s7, s5              // the counter was not changed
  CHECK_RANGE s6, 1, 64, 11

  // ---- 3. instret, straight-line code ----
  nop
  nop
  rdinstret a0
  addi t0, x0, 1
  addi t0, t0, 1
  addi t0, t0, 1
  addi t0, t0, 1
  addi t0, t0, 1
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 6, 12              // the first read + 5 addi
  CHECK t0, 5, 13
  nop
  nop
  rdinstret a0
  csrr a1, minstret            // m-mode alias
  sub  a2, a1, a0
  CHECK a2, 1, 14
  rdinstreth a0
  CHECK a0, 0, 15

  // ---- 4. instret: a taken branch flushes two instructions ----
  nop
  nop
  rdinstret a0
  beq  x0, x0, 1f
  addi t1, x0, 1               // flushed
  addi t1, x0, 2               // flushed
1:addi t2, x0, 3
  addi t2, x0, 4
  addi t2, x0, 5
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 5, 16              // read, beq, three addi; not the two flushed ones

  // ---- 5. instret: load-use bubble ----
  nop
  nop
  rdinstret a0
  lw   t5, 0(s3)
  addi a3, t5, 1               // waits one cycle for the load (a bubble)
  addi a4, x0, 1
  addi a4, x0, 2
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 5, 17
  CHECK a3, 0x12345679, 18

  // ---- 6. instret: multiply with its product used at once (a bubble) ----
  nop
  nop
  rdinstret a0
  mul  a3, s1, s1
  addi a3, a3, 1               // waits one cycle for the product
  addi a4, x0, 1
  addi a4, x0, 2
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 5, 19
  CHECK a3, 152399026, 20      // 12345 * 12345 + 1

  // ---- 7. instret: a divide sends 33 bubbles into the memory stage ----
  nop
  nop
  rdinstret a0
  div  a3, s0, s1
  addi a4, x0, 1
  addi a4, x0, 2
  addi a4, x0, 3
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 5, 21              // read, div, three addi
  CHECK a3, 81004, 22          // 1000000007 / 12345

  // ---- 8. ecall / ebreak do nothing (no traps; rd = x0) ----
  li   a0, 5
  ecall
  ebreak
  CHECK a0, 5, 23

  // cycle values differ between the ideal and the cached run
  li   s4, 0
  li   s5, 0
  li   s6, 0
  li   s7, 0
  j    pass

  TEST_END
