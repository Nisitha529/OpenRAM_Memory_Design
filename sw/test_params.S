// test_params.S - the core's parameters. sim/run.sh params runs it on a core with
//   RESET_PC = 0x8000_0100, MTVEC_RESET = 0x8000_0200, HART_ID = 3, EN_M = 0, EN_A = 0
// so it fails on the default core. At 0x8000_0000, where the default core would start,
// is a jump to fail (check 1).
//
//   RESET_PC      the program starts at 0x8000_0100
//   MTVEC_RESET   the first trap reaches the handler at 0x8000_0200 although the program
//                 never writes mtvec
//   HART_ID       mhartid reads 3
//   EN_M = 0      misa has no M bit, and all eight multiply and divide instructions
//                 are illegal: cause 2, mtval = the instruction, rd not written
//   EN_A = 0      misa has no A bit, and lr.w, sc.w and amo*.w are illegal
//
// The handler counts traps in s8, saves mcause (s9), mepc (s10) and mtval (s11), and
// returns behind the trapping instruction.
#include "common.h"

// one instruction the core lacks: it must trap as illegal and leave its rd (a0) alone
.macro ILLEGAL insn, args:vararg
  addi s7, s7, 1
  li   a0, 0x55
7001: \insn a0, \args
.endm
.macro ILLEGAL_M insn, num
  ILLEGAL \insn, a1, a2
  TRAPPED \num
.endm
.macro TRAPPED num
  li   gp, \num
  bne  s8, s7, fail
  li   t6, 2
  bne  s9, t6, fail
  la   t6, 7001b
  bne  s10, t6, fail
  lw   t6, 0(t6)               // mtval is the instruction itself
  bne  s11, t6, fail
  li   t6, 0x55
  bne  a0, t6, fail
.endm

  .section .text.init
  .globl _start
_start:
  li   gp, 1
  j    fail                    // started at the start of RAM: RESET_PC did not work

  .org 0x100
  li   s7, 0
  li   s8, 0
  auipc a0, 0                  // the PC, 8 bytes behind RESET_PC
  CHECK a0, RAM_BASE + 0x108, 2
  csrr a0, mtvec
  CHECK a0, RAM_BASE + 0x200, 3
  csrr a0, mhartid
  CHECK a0, 3, 4
  csrr a0, misa
  CHECK a0, 0x40000100, 5      // RV32I: no M bit, no A bit
  j    part2

  .org 0x200                   // MTVEC_RESET
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  addi s8, s8, 1
  addi tp, s10, 4
  csrw mepc, tp
  mret

part2:
  addi s7, s7, 1
  ecall
  CHECKR s8, s7, 6
  CHECK s9, 11, 7
  li   a1, 1000
  li   a2, 7
  ILLEGAL_M mul,    8
  ILLEGAL_M mulh,   9
  ILLEGAL_M mulhsu, 10
  ILLEGAL_M mulhu,  11
  ILLEGAL_M div,    12
  ILLEGAL_M divu,   13
  ILLEGAL_M rem,    14
  ILLEGAL_M remu,   15
  add  a0, a1, a2              // ordinary arithmetic is untouched
  CHECK a0, 1007, 16
  CHECKR s8, s7, 17
  li   a3, RAM_BASE + 0x20000  // atomics: illegal, and memory stays as it is
  sw   a2, 0(a3)
  ILLEGAL lr.w, (a3)
  TRAPPED 18
  ILLEGAL sc.w, a1, (a3)
  TRAPPED 19
  ILLEGAL amoswap.w, a1, (a3)
  TRAPPED 20
  ILLEGAL amoadd.w, a1, (a3)
  TRAPPED 21
  lw   a0, 0(a3)
  CHECK a0, 7, 22
  j    pass

  TEST_END
