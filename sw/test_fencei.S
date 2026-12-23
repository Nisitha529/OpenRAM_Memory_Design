// test_fencei.S - fence.i and the write-through L1D.
//
// A program writes instructions into memory with ordinary stores and then runs them.
// fence.i is what makes that work: the stores are already in the L2 (the L1D is
// write-through), and fence.i empties the L1I and fetches again.
//
//   1  copy a small routine to new memory, fence.i, call it
//   2  rewrite one instruction of a routine that has just run (so it is in the L1I),
//      fence.i, run it again: the new instruction runs
//   3  rewrite the instruction right after the fence.i itself
//   4  write with sb / sh, in pieces, then fence.i
//   5  a loop that patches and calls its routine 50 times; the L1I is emptied every time
//   6  fence.i behind a trap has no effect; fence.i in a trap handler
//   7  write-through: a store, then a load of the same word after an L1I miss
//   8  fence.i counts as one instruction
#include "common.h"

#define CODE   (RAM_BASE + 0x18000)                  // where the routines are written
#define BUF    (RAM_BASE + 0x20000)

// the instruction "addi a0, a0, imm"
#define ADDI_A0(imm)   (((imm) << 20) | (10 << 15) | (10 << 7) | 0x13)
#define RET            0x00008067       // jalr x0, 0(ra)

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   s4, CODE
  li   s6, 0
  li   s7, 0                   // the handler reads it (section 6)
  li   s8, 0
  la   t0, handler
  csrw mtvec, t0

  // ---- 1. a new routine ----
  li   t0, ADDI_A0(5)
  sw   t0, 0(s4)
  li   t0, ADDI_A0(7)
  sw   t0, 4(s4)
  li   t0, RET
  sw   t0, 8(s4)
  fence.i
  li   a0, 100
  jalr s4
  CHECK a0, 112, 1

  // ---- 2. rewrite a routine that is in the L1I ----
  li   a0, 0
  jalr s4                      // runs once more, from the L1I
  CHECK a0, 12, 2
  li   t0, ADDI_A0(-20)
  sw   t0, 4(s4)               // 7 -> -20
  fence.i
  li   a0, 0
  jalr s4
  CHECK a0, -15, 3

  // ---- 3. the instruction right behind the fence.i ----
  la   t1, patch3
  li   t0, ADDI_A0(33)
  li   a0, 1
  sw   t0, 0(t1)
  fence.i
patch3:
  addi a0, a0, 1               // replaced by addi a0, a0, 33
  CHECK a0, 34, 4

  // ---- 4. in pieces ----
  li   t0, ADDI_A0(9)
  sh   t0, 0(s4)
  srli t0, t0, 16
  sb   t0, 2(s4)
  srli t0, t0, 8
  sb   t0, 3(s4)
  fence.i
  li   a0, 0
  jalr s4
  CHECK a0, -11, 5             // 9 - 20

  // ---- 5. patch and call, 50 times ----
  li   t2, 50
  li   s5, 0
1:
  li   t0, ADDI_A0(0)
  slli t1, t2, 20
  add  t0, t0, t1              // addi a0, a0, <loop count>
  sw   t0, 0(s4)
  fence.i
  li   a0, 0
  jalr s4
  add  s5, s5, a0              // + count - 20
  addi t2, t2, -1
  bnez t2, 1b
  CHECK s5, 275, 6             // (50 + 49 + ... + 1) - 50 * 20

  // ---- 6. behind a trap, and in a trap handler ----
  li   t0, ADDI_A0(1)
  sw   t0, 0(s4)
  la   s6, 1f
  ecall
  fence.i                      // skipped by the handler: the old routine stays in the L1I
1:
  li   t0, ADDI_A0(2)
  sw   t0, 0(s4)
  li   s7, 1                   // the handler runs fence.i this time
  ecall
  li   a0, 0
  jalr s4
  CHECK a0, -18, 7             // 2 - 20
  CHECK s8, 2, 8

  // ---- 7. write-through ----
  li   t0, 0x5a5a5a5a
  sw   t0, 0(s3)
  jal  far                     // a jump far away: an L1I miss, so the L2 is busy
  lw   a0, 0(s3)
  CHECK a0, 0x5a5a5a5a, 9

  // ---- 8. instret ----
  rdinstret a0
  fence.i
  fence.i
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 3, 10
  li   a0, 0
  li   a1, 0
  j    pass

  TEST_END

  .balign 4
handler:
  addi s8, s8, 1
  beqz s7, 2f
  fence.i
  li   s7, 0
2:
  csrr tp, mepc
  addi tp, tp, 4
  beqz s6, 3f
  mv   tp, s6
  li   s6, 0
3:
  csrw mepc, tp
  mret

  .balign 1024
far:
  ret
