// test_user.S - user mode (PRIV-1, milestone 4): mret into user mode, traps from there back
// into machine mode, and what user mode may not do. sim/run.sh spike compares it with Spike
// (--priv=msu) instruction by instruction.
//
//   1  misa reports S and U; mstatus.MPP keeps machine (11), supervisor (01) and user (00): 10
//      becomes 00, as on Spike; MPRV and TW can be written; mcounteren keeps CY, TM and IR
//   2  mret with MPP = 00 enters user mode at mepc; mstatus then shows MPP = 00
//   3  ecall in user mode: cause 8; the handler sees MPP = 00; mret goes back to user mode
//   4  user mode may not touch machine CSRs (mstatus, mscratch, mhartid): illegal
//      instruction, mtval = the instruction, rd unchanged
//   5  cycle and instret in user mode only with their bit (CY, IR) in mcounteren and scounteren;
//      never writable
//   6  mret in user mode is illegal; so is wfi, with supervisor mode there (as on Spike)
//   7  other traps in user mode (misaligned load, access fault, illegal instruction, ebreak)
//      record MPP = 00 and return to user mode
//   8  back to machine mode; an mret into user mode clears MPRV
//
// The handler counts traps in s8 and saves mcause (s9), mepc (s10), mtval (s11) and
// mstatus (s5). A user-mode ecall asks for a service in a7: 1 mcounteren = scounteren = a0, 2 TW = a0,
// 3 continue in machine mode at a0. Everything else returns behind the trapping instruction.
#include "common.h"

#define BUF   (RAM_BASE + 0x20000)
#define MPP   0x1800
#define MPRV  0x20000
#define TW    0x200000

// one more trap from user mode: this cause, at this label
.macro UFAULT cause, where, num
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \cause
  bne  s9, t6, fail
  la   t6, \where
  bne  s10, t6, fail
  li   t6, MPP
  and  t6, s5, t6
  bnez t6, fail                  // MPP = 00: it came from user mode
.endm

// an illegal instruction in user mode: cause 2, mtval = its bits, a0 keeps 0x55
.macro UILLEGAL num, insn, args:vararg
  li   a0, 0x55
7001: \insn \args
  UFAULT 2, 7001b, \num
  la   t6, 7001b
  lw   t6, 0(t6)
  bne  s11, t6, fail
  li   t6, 0x55
  bne  a0, t6, fail
.endm

// ask machine mode for a service
.macro SERVICE n, value
  li   a7, \n
  li   a0, \value
  ecall
  addi s7, s7, 1
.endm

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   s7, 0
  li   s8, 0
  li   a7, 0
  la   t0, handler
  csrw mtvec, t0

  // ---- 1. machine mode: misa, mstatus fields, mcounteren ----
  csrr a0, misa
  CHECK a0, 0x40141101, 1        // RV32 I M A, S and U
  li   t0, MPP
  csrc mstatus, t0
  li   t0, 0x0800
  csrs mstatus, t0               // MPP = 01: supervisor ...
  csrr a0, mstatus
  li   t0, MPP
  and  a0, a0, t0
  CHECK a0, 0x0800, 2            // ... stays
  li   t0, MPP
  csrc mstatus, t0
  li   t0, 0x1000
  csrs mstatus, t0               // MPP = 10 (reserved) ...
  csrr a0, mstatus
  li   t0, MPP
  and  a0, a0, t0
  CHECK a0, 0, 3                 // ... becomes 00 as well
  li   t0, MPP
  csrs mstatus, t0
  csrr a0, mstatus
  and  a0, a0, t0
  CHECK a0, MPP, 4               // 11 stays
  li   t0, MPRV | TW
  csrs mstatus, t0
  csrr a0, mstatus
  and  a0, a0, t0
  CHECK a0, MPRV | TW, 5
  csrc mstatus, t0
  li   t0, -1
  csrw mcounteren, t0
  csrr a0, mcounteren
  CHECK a0, 7, 6                 // CY, TM, IR
  csrw mcounteren, zero

  // ---- 2. into user mode ----
  li   t0, MPP
  csrc mstatus, t0               // MPP = user
  la   t0, user
  csrw mepc, t0
  mret

user:
  // ---- 3. ecall from user mode ----
t_ecall:
  ecall
  UFAULT 8, t_ecall, 7
  CHECK s5, 0, 8                 // MPP = 00, MPIE = MIE = 0 (MPIE was 0 when the mret copied it)

  // ---- 4. no machine CSRs ----
  UILLEGAL 31, csrr, a0, mstatus
  UILLEGAL 32, csrw, mscratch, a1
  UILLEGAL 33, csrr, a0, mhartid
  UILLEGAL 34, csrr, a0, mepc
  CHECKR s8, s7, 9

  // ---- 5. counters ----
  UILLEGAL 35, csrr, a0, cycle       // mcounteren = 0
  UILLEGAL 36, csrr, a0, instret
  SERVICE 1, 5                   // CY and IR
  csrr a1, cycle
  csrr a2, instret
  csrr a3, cycleh
  csrr a4, instreth
  CHECKR s8, s7, 10              // all allowed now
  UILLEGAL 37, csrw, cycle, zero     // still read-only
  SERVICE 1, 1                   // CY only
  csrr a1, cycle
  UILLEGAL 38, csrr, a0, instret
  UILLEGAL 39, csrr, a0, instreth
  CHECKR s8, s7, 11

  // ---- 6. mret and wfi ----
  UILLEGAL 40, mret
  UILLEGAL 41, wfi               // illegal in user mode when supervisor mode exists
  CHECKR s8, s7, 12

  // ---- 7. other traps from user mode ----
  addi t0, s3, 2
t_mis:
  lw   a0, 0(t0)
  UFAULT 4, t_mis, 13
  li   t0, 0x20000000
t_acc:
  lw   a0, 0(t0)
  UFAULT 5, t_acc, 14
t_ill:
  .word 0
  UFAULT 2, t_ill, 15
t_brk:
  ebreak
  UFAULT 3, t_brk, 16
  li   t0, 0x5a5a
  sw   t0, 0(s3)                 // memory works in user mode
  lw   a0, 0(s3)
  CHECK a0, 0x5a5a, 17

  // ---- 8. back to machine mode ----
  la   a5, machine
  li   a7, 3
  mv   a0, a5
  ecall
  j    fail                      // not reached
machine:
  addi s7, s7, 1
  csrr a0, mstatus               // machine mode again: CSRs work
  li   t0, MPP
  and  a0, a0, t0
  CHECK a0, 0, 18                // MPP = user, the least privileged mode, after an mret
  li   t0, MPRV
  csrs mstatus, t0               // MPRV = 1, MPP = user: the mret into user mode clears it
  la   t0, user2
  csrw mepc, t0
  mret
user2:
t_ecall2:
  ecall
  UFAULT 8, t_ecall2, 19
  li   t0, MPRV
  and  t0, s5, t0
  CHECK t0, 0, 20
  la   a0, done
  li   a7, 3
  ecall
done:
  addi s7, s7, 1
  CHECKR s8, s7, 21

  // these depend on the clock
  li   a1, 0
  li   a2, 0
  li   a3, 0
  li   a4, 0
  j    pass

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  csrr s5, mstatus
  addi s8, s8, 1
  li   tp, 8
  bne  s9, tp, 1f                // not a user ecall
  li   tp, 1
  beq  a7, tp, 2f
  li   tp, 2
  beq  a7, tp, 3f
  li   tp, 3
  beq  a7, tp, 4f
  j    1f
2:
  csrw mcounteren, a0
  csrw scounteren, a0            // with supervisor mode, user mode needs both
  j    1f
3:
  li   tp, TW
  csrc mstatus, tp
  beqz a0, 1f
  csrs mstatus, tp
  j    1f
4:
  csrw mepc, a0                  // continue in machine mode at a0
  li   tp, MPP
  csrs mstatus, tp
  li   a7, 0
  mret
1:
  addi tp, s10, 4
  csrw mepc, tp
  li   a7, 0
  mret
