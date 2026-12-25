// test_trap.S - traps (milestone 1): ecall, ebreak, illegal instructions,
// illegal CSR accesses, misaligned loads / stores / jump targets, mret, and the
// six trap rules (docs/core_roadmap_proposal.md, section 4).
//
// The handler records every trap: s8 counts traps, s9 = mcause, s10 = mepc,
// s11 = mtval, s5 = mstatus as seen inside the handler. It returns to mepc + 4
// (skipping the trapping instruction), or to the address in s6 if s6 is not
// zero (and then clears s6). The second way lets a check skip the instruction
// right behind the faulting one as well, to prove that instruction had no
// effect while the trap was being taken (rule 3).
// s7 counts the traps the checks expect.
#include "common.h"

#define BUF   (RAM_BASE + 0x20000)

// one more trap, with this cause, taken by the instruction at this label
.macro TRAPPED cause, where, num
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \cause
  bne  s9, t6, fail
  la   t6, \where
  bne  s10, t6, fail
.endm

// no trap since the last check
.macro NOTRAP num
  li   gp, \num
  bne  s8, s7, fail
.endm

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   s4, 0
  li   s6, 0
  li   s7, 0
  li   s8, 0
  la   t0, trap_handler
  csrw mtvec, t0
  li   t0, 0x12345678
  sw   t0, 0(s3)
  li   t0, 0x9abcdef0
  sw   t0, 4(s3)
  addi t0, s3, 1               // an odd address, loaded in section 5
  sw   t0, 8(s3)
  sw   zero, 12(s3)            // section 7 checks nothing is stored here

  // ---- 1. mtvec reads back (its two low bits: sim/tb_params.v) ----
  la   t0, trap_handler
  csrw mtvec, t0
  csrr a0, mtvec
  CHECKR a0, t0, 1

  // ---- 2. ecall, ebreak: cause 11 / 3 ----
  li   s11, -1
t_ecall:
  ecall
  TRAPPED 11, t_ecall, 2
  CHECK s11, 0, 3
  li   s11, -1
t_ebreak:
  ebreak
  TRAPPED 3, t_ebreak, 4
  // The specification allows two values in mtval here: 0 (this core) or the PC (Spike).
  // No branch on it, so that both simulators take the same path.
  snez t0, s11
  sub  t1, s11, s10
  snez t1, t1
  and  t0, t0, t1              // 1 if it is neither of them
  CHECK t0, 0, 5

  // ---- 3. illegal instructions: cause 2, mtval = the instruction, rd not written ----
  li   a0, 0x55
t_ill0:
  .word 0x00000000
  TRAPPED 2, t_ill0, 6
  CHECK s11, 0x00000000, 7
  li   t6, 0x55
t_ill1:
  .word 0xffffffff             // rd field = t6
  mv   a1, t6
  TRAPPED 2, t_ill1, 8
  CHECK s11, 0xffffffff, 9
  CHECK a1, 0x55, 10
t_ill2:
  .word 0x02051513             // slli a0, a0, 32: shift amount too big for RV32
  TRAPPED 2, t_ill2, 11
  CHECK s11, 0x02051513, 12
t_ill3:
  .word 0x0009b503             // ld a0, 0(s3): no 64-bit loads
  TRAPPED 2, t_ill3, 13
t_ill4:
  .word 0x00200073             // uret: no longer in the specification
  TRAPPED 2, t_ill4, 14
  CHECK a0, 0x55, 15

  // ---- 4. illegal CSR accesses: cause 2, mtval = the instruction ----
t_csr0:
  csrr a0, 0x7c0               // a CSR that does not exist
  TRAPPED 2, t_csr0, 16
  CHECK s11, 0x7c002573, 17
  CHECK a0, 0x55, 18
t_csr1:
  csrrw x0, 0xc00, t0          // a write to cycle (read-only)
  TRAPPED 2, t_csr1, 19
  li   t1, 0
t_csr2:
  csrrs a0, mhartid, t1        // rs1 is not x0: a write, even of nothing
  TRAPPED 2, t_csr2, 20
  CHECK a0, 0x55, 21
t_csr3:
  csrrwi x0, 0xf11, 0          // csrrw always writes (mvendorid, read-only)
  TRAPPED 2, t_csr3, 22
  csrrs  a1, mhartid, x0       // plain reads of read-only CSRs are fine
  csrrsi a2, 0xf11, 0
  NOTRAP 23

  // ---- 5. misaligned loads: cause 4, mtval = address, rd not written ----
t_lw:
  lw   a0, 1(s3)
  TRAPPED 4, t_lw, 24
  addi t0, s3, 1
  CHECKR s11, t0, 25
  CHECK a0, 0x55, 26
t_lw2:
  lw   a0, 2(s3)
  TRAPPED 4, t_lw2, 27
t_lh:
  lh   a0, 3(s3)
  TRAPPED 4, t_lh, 28
  addi t0, s3, 3
  CHECKR s11, t0, 29
t_lhu:
  lhu  a0, 1(s3)
  TRAPPED 4, t_lhu, 30
  CHECK a0, 0x55, 31
  lh   a0, 2(s3)               // aligned halfword and byte: no trap
  lbu  a1, 3(s3)
  NOTRAP 32
  CHECK a0, 0x1234, 33
  CHECK a1, 0x12, 34
  lw   a1, 8(s3)               // a1 = BUF + 1 ...
t_lwfw:
  lw   a2, 0(a1)               // ... forwarded as the address of the next load
  TRAPPED 4, t_lwfw, 35
  CHECKR s11, a1, 36

  // ---- 6. misaligned stores: cause 6, mtval = address, memory unchanged ----
  li   t0, 0x11111111
t_sw:
  sw   t0, 2(s3)
  TRAPPED 6, t_sw, 37
  addi t1, s3, 2
  CHECKR s11, t1, 38
t_sh:
  sh   t0, 5(s3)
  TRAPPED 6, t_sh, 39
  lw   a0, 0(s3)
  CHECK a0, 0x12345678, 40
  lw   a0, 4(s3)
  CHECK a0, 0x9abcdef0, 41
  sh   t0, 6(s3)               // aligned halfword and byte: stored
  sb   t0, 1(s3)
  NOTRAP 42
  lw   a0, 0(s3)
  CHECK a0, 0x12341178, 43
  lw   a0, 4(s3)
  CHECK a0, 0x1111def0, 44

  // ---- 7. rule 3: the instruction behind a trap has no effect ----
  // The handler resumes after it (s6), so it never runs at all.
  li   t0, 0x22222222
  la   s6, r_blk0
t_blk0:
  lw   a0, 1(s3)               // traps in the memory stage ...
  sw   t0, 12(s3)              // ... while this store is in execute
r_blk0:
  TRAPPED 4, t_blk0, 45
  la   s6, r_blk1
t_blk1:
  ecall
  sw   t0, 12(s3)
r_blk1:
  TRAPPED 11, t_blk1, 46
  la   s6, r_blk2
t_blk2:
  sw   t0, 1(s3)
  sw   t0, 12(s3)
r_blk2:
  TRAPPED 6, t_blk2, 47
  lw   a0, 12(s3)
  CHECK a0, 0, 48
  lw   a0, 0(s3)
  CHECK a0, 0x12341178, 49
  li   a1, 0x55
  li   a2, 1000
  li   a3, 7
  la   s6, r_blk3
t_blk3:
  lw   a0, 1(s3)
  mul  a1, a2, a3
r_blk3:
  TRAPPED 4, t_blk3, 50
  CHECK a1, 0x55, 51
  la   s6, r_blk4
t_blk4:
  lw   a0, 1(s3)
  div  a1, a2, a3              // starts while the load traps: cancelled (rule 6)
r_blk4:
  TRAPPED 4, t_blk4, 52
  CHECK a1, 0x55, 53

  // ---- 8. rule 6: after the return, a cancelled divide runs again ----
t_div0:
  lw   a0, 1(s3)
  div  a1, a2, a3
  TRAPPED 4, t_div0, 54
  CHECK a1, 142, 55
t_div1:
  lw   a0, 1(s3)
  rem  a1, a2, a3
  mul  a4, a2, a3
  TRAPPED 4, t_div1, 56
  CHECK a1, 6, 57
  CHECK a4, 7000, 58
  // a divide in front of a trap finishes first
  li   a1, 0
  divu a1, a2, a3
t_div2:
  ecall
  TRAPPED 11, t_div2, 59
  CHECK a1, 142, 60

  // ---- 9. the instruction in front of a trap always finishes ----
  li   t0, 0x33333333
  sw   t0, 12(s3)
t_old0:
  ecall
  TRAPPED 11, t_old0, 61
  lw   a0, 12(s3)
  CHECK a0, 0x33333333, 62
  lw   a0, 4(s3)
t_old1:
  ebreak
  TRAPPED 3, t_old1, 63
  CHECK a0, 0x1111def0, 64

  // ---- 10. no forwarding from a load that traps ----
  li   a0, 0x55
t_fw:
  lw   a0, 1(s3)
  addi a1, a0, 1               // runs after the return, with the old a0
  TRAPPED 4, t_fw, 65
  CHECK a1, 0x56, 66

  // ---- 11. back-to-back traps ----
  ecall
t_b2b:
  ebreak                       // the first instruction after the mret traps too
  addi s7, s7, 1
  TRAPPED 3, t_b2b, 67

  // ---- 12. misaligned jump / branch targets: cause 0, mepc = the jump,
  //          mtval = the target, rd not written ----
  la   t0, t_jalr
  addi t0, t0, 2
  li   ra, 0x55
t_jalr:
  jalr ra, 0(t0)
  TRAPPED 0, t_jalr, 68
  CHECKR s11, t0, 69
  CHECK ra, 0x55, 70
t_jal:
  .word 0x006000ef             // jal ra, . + 6
  TRAPPED 0, t_jal, 71
  la   t0, t_jal + 6
  CHECKR s11, t0, 72
  CHECK ra, 0x55, 73
t_beq:
  .word 0x00000363             // beq x0, x0, . + 6 (taken)
  TRAPPED 0, t_beq, 74
  la   t0, t_beq + 6
  CHECKR s11, t0, 75
  .word 0x00001363             // bne x0, x0, . + 6 (not taken: no trap)
  NOTRAP 76

  // ---- 13. mstatus: MIE moves to MPIE on a trap and back on mret ----
  // (no interrupt sources yet, so MIE = 1 is safe)
  csrr a0, mstatus
  CHECK a0, 0x0080, 77         // MPIE = 1 after the mrets above; MPP = 00 (user, the least
                               // privileged mode) after an mret
  csrsi mstatus, 8
t_ms0:
  ecall
  TRAPPED 11, t_ms0, 78
  CHECK s5, 0x1880, 79         // in the handler: MPIE = old MIE = 1, MIE = 0
  csrr a0, mstatus
  CHECK a0, 0x0088, 80         // after mret: MIE = 1 again
  csrci mstatus, 8
t_ms1:
  ecall
  TRAPPED 11, t_ms1, 81
  CHECK s5, 0x1800, 82
  csrr a0, mstatus
  CHECK a0, 0x0080, 83

  // ---- 14. rule 5: a CSR write is seen by the very next instruction ----
  la   t0, handler2
  csrw mtvec, t0
  ecall                        // goes to the new handler at once
  CHECK s4, 0x42, 84
  NOTRAP 85                    // handler2 does not count
  la   t0, trap_handler
  csrw mtvec, t0
  li   t0, 5
  csrw mscratch, t0
  li   t1, 9
  csrrw a0, mscratch, t1       // swap
  csrr a1, mscratch
  CHECK a0, 5, 86
  CHECK a1, 9, 87
  li   t0, 0x103
  csrw mepc, t0
  csrr a0, mepc
  CHECK a0, 0x100, 88          // mepc holds 4-byte aligned addresses only
  la   t0, r_mret
  csrw mepc, t0
  li   t0, 0x1800
  csrs mstatus, t0             // MPP = machine: an mret since the last trap left it at user
  mret                         // an mret outside a handler: a jump to mepc
  j    fail
r_mret:
  NOTRAP 89

  // ---- 15. instret: the trapping instruction is not counted, the handler is ----
  csrr a0, instret
  ecall
  csrr a1, instret
  addi s7, s7, 1
  sub  a2, a1, a0
  CHECK a2, 10, 90             // the first csrr + 9 handler instructions
  csrr a0, instret
  lw   a2, 1(s3)
  csrr a1, instret
  addi s7, s7, 1
  sub  a2, a1, a0
  CHECK a2, 10, 91

  // ---- 16. legal instructions that must not trap ----
  wfi                          // no interrupts to wait for: a nop
  fence
  fence.i
  nop
  NOTRAP 92
  j    pass

  TEST_END

  // s6 = 0 path: 9 instructions (section 15 counts them)
  .balign 4
trap_handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  csrr s5, mstatus
  addi s8, s8, 1
  addi tp, s10, 4
  beqz s6, 2f
  mv   tp, s6
  li   s6, 0
2:
  csrw mepc, tp
  mret

  .balign 4
handler2:
  li   s4, 0x42
  csrr tp, mepc
  addi tp, tp, 4
  csrw mepc, tp
  mret
