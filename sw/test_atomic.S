// test_atomic.S - the A extension (rtl/core/atomic.v): lr.w, sc.w and the nine amo*.w.
//
//   1  every amo*.w on operands where signed, unsigned and overflow behaviour differ:
//      rd gets the old value, memory the new one
//   2  registers: rd = x0, rd = rs1, rd = rs2; the result used by the next instruction;
//      address and operand forwarded from an ALU instruction, a load and a multiply
//   3  neighbours: store -> amo -> load on one word, amo -> amo, amo between divides,
//      amos that miss in the caches, bytes around the word untouched
//   4  lr.w / sc.w: success, no reservation, wrong address, a second sc.w, a store in
//      between (still works), a trap in between (fails), a counting loop
//   5  misaligned atomics trap (lr.w: 4, the others: 6) and change nothing
//   6  rule 3: an atomic behind a trapping instruction has no effect
//   7  an atomic counts as one instruction
//
// The trap handler counts in s8, saves mcause (s9) and mtval (s11), and returns to s6 if
// it is not zero (then clears it), else behind the trapping instruction.
#include "common.h"

#define BUF   (RAM_BASE + 0x20000)

// a value in memory, one amo, then: old value in rd, new value in memory
.macro AMO op, mem, reg, new, num
  li   t0, \mem
  li   t1, \reg
  sw   t0, 0(s3)
  \op  t2, t1, (s3)
  lw   t3, 0(s3)
  CHECK t2, \mem, \num
  CHECK t3, \new, \num
.endm

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   s6, 0
  li   s8, 0
  la   t0, handler
  csrw mtvec, t0

  // ---- 1. every operation ----
  AMO amoswap.w, 0x12345678, 0x9abcdef0, 0x9abcdef0, 1
  AMO amoadd.w,  0x7fffffff, 1,          0x80000000, 2
  AMO amoadd.w,  0xffffffff, 1,          0,          3
  AMO amoxor.w,  0xff00ff00, 0x0ff00ff0, 0xf0f0f0f0, 4
  AMO amoand.w,  0xff00ff00, 0x0ff00ff0, 0x0f000f00, 5
  AMO amoor.w,   0xff00ff00, 0x0ff00ff0, 0xfff0fff0, 6
  AMO amomin.w,  0x80000000, 0x7fffffff, 0x80000000, 7
  AMO amomin.w,  5,          -3,         0xfffffffd, 8
  AMO amomax.w,  0x80000000, 0x7fffffff, 0x7fffffff, 9
  AMO amomax.w,  5,          -3,         5,          10
  AMO amominu.w, 0x80000000, 0x7fffffff, 0x7fffffff, 11
  AMO amominu.w, 5,          -3,         5,          12
  AMO amomaxu.w, 0x80000000, 0x7fffffff, 0x80000000, 13
  AMO amomaxu.w, 5,          -3,         0xfffffffd, 14
  AMO amomin.w,  9,          9,          9,          15
  AMO amomaxu.w, 9,          9,          9,          16

  // ---- 2. registers and forwarding ----
  li   t0, 100
  sw   t0, 0(s3)
  li   t1, 11
  amoadd.w x0, t1, (s3)        // rd = x0: memory still changes
  lw   a0, 0(s3)
  CHECK a0, 111, 17
  CHECK x0, 0, 18
  mv   a1, s3
  amoadd.w a1, t1, (a1)        // rd = rs1
  CHECK a1, 111, 19
  li   a2, 5
  amoadd.w a2, a2, (s3)        // rd = rs2
  CHECK a2, 122, 20
  lw   a0, 0(s3)
  CHECK a0, 127, 21
  amoadd.w a3, t1, (s3)
  addi a4, a3, 1               // the result is used at once
  CHECK a4, 128, 22
  amoadd.w a3, t1, (s3)
  beq  a3, x0, fail            // ... by a branch
  li   gp, 23
  addi a5, s3, 16              // address from the instruction before
  amoswap.w a3, t1, (a5)
  lw   a0, 16(s3)
  CHECK a0, 11, 24
  sw   a5, 4(s3)
  lw   a6, 4(s3)
  amoadd.w a3, t1, (a6)        // address from the load before
  CHECK a3, 11, 25
  lw   a7, 0(s3)
  amoswap.w a3, a7, (a5)       // operand from the load before
  lw   a0, 0(a5)
  CHECKR a0, a7, 26
  li   t0, 7
  mul  t1, t0, t0
  amoswap.w a3, t1, (a5)       // operand from a multiply
  lw   a0, 0(a5)
  CHECK a0, 49, 27

  // ---- 3. neighbours ----
  li   t0, 1
  li   t1, 2
  sw   t0, 32(s3)
  addi a5, s3, 32
  amoadd.w a0, t1, (a5)        // sees the store right in front of it
  amoadd.w a1, t1, (a5)        // and the amo right in front of it
  lw   a2, 32(s3)              // and the load sees the amo
  CHECK a0, 1, 28
  CHECK a1, 3, 29
  CHECK a2, 5, 30
  sw   t1, 32(s3)              // a store right behind an amo wins
  amoadd.w a0, t1, (a5)
  sw   t0, 32(s3)
  lw   a2, 32(s3)
  CHECK a2, 1, 31
  li   s0, 1000000007
  li   s1, 12345
  div  a3, s0, s1              // an amo between two divides
  amoadd.w a0, a3, (a5)
  rem  a4, s0, s1
  lw   a2, 32(s3)
  CHECK a3, 81004, 32
  CHECK a4, 5627, 33
  CHECK a2, 81005, 34
  // 16 lines that fall into the same places of the L1D and the L2
  li   t4, 16
  mv   t5, s3
1:
  addi t5, t5, 1024
  li   t0, 0x01020304
  sw   t0, -4(t5)
  sw   t0, 4(t5)
  sw   t4, 0(t5)
  addi t4, t4, -1
  bnez t4, 1b
  li   t4, 16
  mv   t5, s3
  li   a0, 0
1:
  addi t5, t5, 1024
  amoadd.w a1, t4, (t5)        // adds the same number again
  add  a0, a0, a1
  addi t4, t4, -1
  bnez t4, 1b
  CHECK a0, 136, 35            // 16 + 15 + ... + 1
  li   t4, 16
  mv   t5, s3
  li   a0, 0
1:
  addi t5, t5, 1024
  lw   a1, 0(t5)
  add  a0, a0, a1
  li   gp, 36
  li   t0, 0x01020304
  lw   a1, -4(t5)              // the words next to it are as they were
  bne  a1, t0, fail
  lw   a1, 4(t5)
  bne  a1, t0, fail
  addi t4, t4, -1
  bnez t4, 1b
  CHECK a0, 272, 37

  // ---- 4. lr.w / sc.w ----
  li   t0, 50
  li   t1, 60
  sw   t0, 0(s3)
  sc.w a0, t1, (s3)            // no reservation yet
  lw   a1, 0(s3)
  CHECK a0, 1, 38
  CHECK a1, 50, 39
  lr.w a2, (s3)
  sc.w a0, t1, (s3)
  lw   a1, 0(s3)
  CHECK a2, 50, 40
  CHECK a0, 0, 41
  CHECK a1, 60, 42
  sc.w a0, t0, (s3)            // the reservation is used up
  lw   a1, 0(s3)
  CHECK a0, 1, 43
  CHECK a1, 60, 44
  lr.w a2, (s3)
  addi a5, s3, 4
  sw   x0, 0(a5)
  sc.w a0, t1, (a5)            // another address: fails ...
  lw   a1, 0(a5)
  CHECK a0, 1, 45
  CHECK a1, 0, 46
  sc.w a0, t0, (s3)            // ... and clears the reservation all the same
  CHECK a0, 1, 47
  lr.w a2, (s3)
  lr.w a2, (a5)                // the newer reservation counts
  sc.w a0, t1, (s3)
  CHECK a0, 1, 48
  lr.w a2, (s3)
  sw   t0, 8(s3)               // a store elsewhere does not disturb it
  sc.w a0, t0, (s3)
  addi a3, a0, 5               // result used at once
  CHECK a3, 5, 49
  lr.w a2, (s3)
  ecall                        // a trap does (the handler has no sc.w)
  sc.w a0, t1, (s3)
  lw   a1, 0(s3)
  add  a0, a0, a1
  CHECK a0, 51, 50             // it failed (1), and the word is still 50
  li   t4, 200                 // the usual loop
  sw   x0, 0(s3)
1:
  lr.w a0, (s3)
  addi a0, a0, 3
  sc.w a1, a0, (s3)
  bnez a1, 1b
  addi t4, t4, -1
  bnez t4, 1b
  lw   a0, 0(s3)
  CHECK a0, 600, 51

  // ---- 5. misaligned ----
  li   s8, 0
  li   a0, 0x55
  addi a5, s3, 2
  lr.w a0, (a5)
  CHECK s9, 4, 52
  CHECKR s11, a5, 53
  CHECK a0, 0x55, 54
  amoadd.w a0, t1, (a5)
  CHECK s9, 6, 55
  CHECKR s11, a5, 56
  addi a5, s3, 1
  lr.w a2, (s3)
  li   s9, 0
  sc.w a0, t1, (a5)
  CHECK s9, 6, 57
  CHECK a0, 0x55, 58
  CHECK s8, 3, 59
  lw   a1, 0(s3)
  CHECK a1, 600, 60

  // ---- 6. behind a trap ----
  li   a0, 0x55
  la   s6, 1f
  ecall
  amoadd.w a0, t1, (s3)
1:
  la   s6, 1f
  lw   a1, 1(s3)
  amoswap.w a0, t1, (s3)
1:
  lr.w a2, (s3)
  la   s6, 1f
  ecall
  sc.w a0, t1, (s3)
1:
  CHECK s8, 6, 61
  CHECK a0, 0x55, 62
  lw   a1, 0(s3)
  CHECK a1, 600, 63
  lr.w a2, (s3)                // and the next pair works
  sc.w a0, t0, (s3)
  CHECK a0, 0, 64

  // ---- 7. instret ----
  rdinstret a0
  amoadd.w a2, t1, (s3)
  lr.w a2, (s3)
  sc.w a2, t1, (s3)
  sc.w a2, t1, (s3)
  rdinstret a1
  sub  a2, a1, a0
  CHECK a2, 5, 65              // the first read and four atomics
  li   a0, 0                   // instruction counts differ between programs, not runs
  li   a1, 0
  j    pass

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s11, mtval
  addi s8, s8, 1
  csrr tp, mepc
  addi tp, tp, 4
  beqz s6, 2f
  mv   tp, s6
  li   s6, 0
2:
  csrw mepc, tp
  mret
