// test_super.S - supervisor mode (milestone 5, step 5a): the supervisor CSRs, delegation of
// exceptions and interrupts to supervisor mode, sret, and what TW, TVM and TSR forbid. There
// are no devices in it, so sim/run.sh spike compares it with Spike instruction by
// instruction; the supervisor interrupts are raised by software (mip, sip), which Spike
// takes at the same instruction.
//
//   1  machine mode: misa; the bits of medeleg, mideleg and mie that exist; sie and sip show
//      only delegated bits, and sie writes reach only those; sip writes only SSIP; sstatus
//      is a view of mstatus; TVM, TW, TSR; sscratch, sepc, scause, stval, stvec (vectored
//      bit), satp, scounteren; mstatush (all 0)
//   2  a delegated exception taken in machine mode stays in machine mode
//   3  mret into supervisor mode clears MPRV; ecall there: cause 9, MPP = 01; no machine
//      CSRs and no mret in supervisor mode; counters need only mcounteren; wfi only while
//      TW = 0, sfence.vma and satp only while TVM = 0, sret only while TSR = 0; sret to
//      supervisor mode sets SIE = SPIE, SPIE = 1, SPP = user
//   4  delegated exceptions from supervisor mode go to stvec with scause, sepc, stval and
//      SPP = 1; the others still go to machine mode
//   5  user mode, entered with sret: ecall and illegal instructions (sstatus, sret, sfence.vma,
//      wfi, counters without scounteren) go to supervisor mode with SPP = 0; an exception
//      that is not delegated goes to machine mode with MPP = 00; a branch that shares
//      sfence.vma's top bits is still a branch
//   6  a fetch from an address with nothing behind it in user mode: cause 1, mtval = the
//      address, whatever the garbage bits fetched there look like (here an mscratch write)
//   7  supervisor interrupts: a delegated one waits for SIE in supervisor mode, is taken in
//      user mode even with SIE = 0, and never in machine mode; the order is SEI, SSI, STI;
//      one that is not delegated is taken in machine mode from supervisor mode, with MIE = 0
//   8  vectored mode (bit 0 of mtvec and stvec): an interrupt goes to base + 4 x cause, an
//      exception to base
//   9  sret from machine mode clears MPRV, enters the mode in SPP and sets SPIE = 1
//
// Both handlers count traps in s8 and save the cause (s9), epc (s10), tval (s11) and status
// at entry (s5: mstatus or sstatus); s6 says which one ran (3 machine, 1 supervisor). If s4 is
// not 0, they log the cause there (s4 += 4). For an interrupt they clear the bit in mip (the
// machine handler) or the bit in sip and sie (the supervisor one: STIP and SEIP are read-only
// there) and return to the same instruction; for an exception they return behind it, or to ra
// after a fetch fault. Services: an ecall to machine mode with a7 = n (see m_handler), and
// an ecall from user mode to supervisor mode with a7 = 10 continues in supervisor mode at a0.
#include "common.h"

#define BUF   (RAM_BASE + 0x20000)
#define MPP   0x1800
#define MPP_S 0x0800
#define MPRV  0x20000
#define SUM   0x40000
#define MXR   0x80000
#define TVM   0x100000
#define TW    0x200000
#define TSR   0x400000
#define SIE   0x2
#define SPIE  0x20
#define SPP   0x100
#define SSIP  0x2
#define STIP  0x20
#define SEIP  0x200
#define MSCRATCH_WRITE 0x34001073      // csrw mscratch, zero

// trap number s7 + 1: handled in this mode (3 or 1), with this cause, at this label
.macro TRAP mode, cause, where, num
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \mode
  bne  s6, t6, fail
  li   t6, \cause
  bne  s9, t6, fail
  la   t6, \where
  bne  s10, t6, fail
.endm

// an illegal instruction, handled in this mode: tval = its bits, a0 keeps 0x55
.macro ILL mode, num, insn, args:vararg
  li   a0, 0x55
7001: \insn \args
  TRAP \mode, 2, 7001b, \num
  la   t6, 7001b
  lw   t6, 0(t6)
  bne  s11, t6, fail
  li   t6, 0x55
  bne  a0, t6, fail
.endm

// fail unless (reg & mask) == val
.macro CHECK_BITS reg, mask, val, num
  li   gp, \num
  li   t6, \mask
  and  t6, \reg, t6
  li   t5, \val
  bne  t6, t5, fail
.endm

// ask machine mode for a service (an ecall from supervisor or user mode, not delegated)
.macro SERVICE n, value
  li   a7, \n
  li   a0, \value
  ecall
  addi s7, s7, 1
.endm

  .section .text.init
  .globl _start
_start:
  j    start
  .word MSCRATCH_WRITE           // what the memory holds at offsets 4 and 8 (section 6)
  .word MSCRATCH_WRITE
start:
  li   s3, BUF
  li   s7, 0
  li   s8, 0
  li   s4, 0
  li   s1, 0
  li   a7, 0
  la   t0, m_handler
  csrw mtvec, t0
  la   t0, s_handler
  csrw stvec, t0
  li   t0, MPP
  csrs mstatus, t0               // MPP after reset is open (the core: 11, Spike: 00)

  // ---- 1. machine mode: which supervisor bits and CSRs exist ----
  csrr a0, misa
  CHECK a0, 0x40141101, 1        // RV32 I M A, S and U
  li   t0, -1
  csrw medeleg, t0
  csrr a0, medeleg
  CHECK a0, 0x8B3FF, 2           // causes 0-9, 12, 13, 15, 19: not 11 (ecall from machine mode)
  csrw medeleg, zero
  csrw mideleg, t0
  csrr a0, mideleg
  CHECK a0, 0x222, 3             // SSI, STI, SEI
  csrw mideleg, zero
  csrw mie, t0
  csrr a0, mie
  CHECK a0, 0xAAA, 4             // machine and supervisor: software, timer, external
  li   t0, 0x222
  csrw mie, t0
  csrr a0, sie
  CHECK a0, 0, 5                 // sie: only delegated bits, none yet
  csrw mideleg, t0
  csrr a0, sie
  CHECK a0, 0x222, 6
  csrw sie, zero
  csrr a0, mie
  CHECK a0, 0, 7                 // sie writes reach mie ...
  li   t0, STIP
  csrw mideleg, t0
  li   t0, -1
  csrw sie, t0
  csrr a0, mie
  CHECK a0, STIP, 8              // ... but only for the delegated bits
  csrw mie, zero
  li   t0, 0x222
  csrw mideleg, t0
  csrs mip, t0                   // machine mode raises all three (none enabled)
  csrr a0, sip
  CHECK a0, 0x222, 9
  li   t0, 0x220
  csrc sip, t0
  csrr a0, sip
  CHECK a0, 0x222, 10            // STIP and SEIP are read-only in sip
  csrci sip, SSIP
  csrr a0, sip
  CHECK a0, 0x220, 11            // SSIP is not
  li   t0, 0x220
  csrc mip, t0
  csrr a0, sip
  CHECK a0, 0, 12
  csrw mideleg, zero
  // sstatus: SIE, SPIE, SPP, SUM, MXR of mstatus, nothing else
  li   t0, SIE | SPIE | SPP
  csrs mstatus, t0
  csrr a0, sstatus
  CHECK a0, SIE | SPIE | SPP, 13
  li   t0, SUM | MXR
  csrs sstatus, t0
  csrr a0, mstatus
  CHECK_BITS a0, SUM | MXR | SIE | SPIE | SPP, SUM | MXR | SIE | SPIE | SPP, 14
  li   t0, SUM | MXR | SIE | SPIE | SPP
  csrc sstatus, t0
  li   t0, 0x88 | MPRV | TVM | TW | TSR   // MIE, MPIE and the rest: not in sstatus
  csrs mstatus, t0
  csrr a0, sstatus
  CHECK a0, 0, 15
  csrr a0, mstatus
  CHECK_BITS a0, MPRV | TVM | TW | TSR, MPRV | TVM | TW | TSR, 16
  li   t0, 0x88 | MPRV | TVM | TW | TSR
  csrc mstatus, t0
  // the supervisor registers
  li   t0, -1
  csrw sscratch, t0
  csrr a0, sscratch
  CHECK a0, -1, 17
  csrw sepc, t0
  csrr a0, sepc
  CHECK a0, 0xFFFFFFFC, 18       // 4-byte aligned
  li   t0, 0x80000009
  csrw scause, t0
  csrr a0, scause
  CHECK a0, 0x80000009, 19
  li   t0, -1
  csrw stval, t0
  csrr a0, stval
  CHECK a0, -1, 20
  csrw stvec, t0
  csrr a0, stvec
  CHECK a0, 0xFFFFFFFD, 21       // bit 0: vectored; bit 1 reads 0
  la   t0, s_handler
  csrw stvec, t0
  li   t0, 0x80012345
  csrw satp, t0
  csrr a0, satp
  CHECK a0, 0x80012345, 22       // Sv32 and a page number (no address-space IDs: not written)
  csrw satp, zero
  li   t0, -1
  csrw scounteren, t0
  csrr a0, scounteren
  CHECK a0, 7, 23                // CY, TM, IR
  csrw scounteren, zero
  csrr a0, 0x310                 // mstatush (32-bit only): all 0, writes are ignored
  CHECK a0, 0, 98
  li   t0, -1
  csrw 0x310, t0
  csrr a0, 0x310
  CHECK a0, 0, 99
  csrw sepc, zero
  csrw stval, zero
  csrw scause, zero

  // ---- 2. a delegated exception in machine mode stays there ----
  li   t0, 1 << 2
  csrw medeleg, t0
t_mill:
  .word 0
  TRAP 3, 2, t_mill, 24
  csrw medeleg, zero

  // ---- 3. supervisor mode ----
  li   t0, MPP
  csrc mstatus, t0
  li   t0, MPP_S | MPRV          // MPP = supervisor; the mret clears MPRV
  csrs mstatus, t0
  la   t0, super
  csrw mepc, t0
  mret
super:
  csrr a0, sstatus               // supervisor CSRs work
  csrr a0, sscratch
t_secall:
  ecall
  TRAP 3, 9, t_secall, 25
  CHECK_BITS s5, MPP | MPRV, MPP_S, 26   // from supervisor mode; MPRV = 0
  ILL  3, 27, csrr, a0, mstatus  // machine CSRs: illegal, to machine mode
  ILL  3, 28, csrw, mscratch, a1
  ILL  3, 29, csrr, a0, mhartid
  ILL  3, 30, mret
  CHECK_BITS s5, MPP, MPP_S, 31
  // counters: mcounteren only
  ILL  3, 32, csrr, a0, cycle
  SERVICE 1, 5                   // mcounteren = CY, IR
  csrr a1, cycle
  csrr a2, instret
  csrr a3, cycleh
  CHECKR s8, s7, 33
  ILL  3, 34, csrr, a0, time     // not here: no time CSR
  // TW: wfi
  wfi
  CHECKR s8, s7, 35
  SERVICE 4, TW
  ILL  3, 36, wfi
  SERVICE 5, TW
  // TVM: sfence.vma and satp
  sfence.vma
  csrr a0, satp
  csrw satp, zero
  CHECKR s8, s7, 37
  SERVICE 4, TVM
  ILL  3, 38, sfence.vma
  ILL  3, 39, csrr, a0, satp
  SERVICE 5, TVM
  // TSR: sret
  SERVICE 4, TSR
  ILL  3, 40, sret
  SERVICE 5, TSR
  // sret to supervisor mode
  li   t0, SPP | SPIE
  csrs sstatus, t0
  csrci sstatus, SIE
  la   t0, s_back
  csrw sepc, t0
  sret
s_back:
  csrr a0, sstatus
  CHECK_BITS a0, SPP | SPIE | SIE, SPIE | SIE, 41   // SIE = SPIE, SPIE = 1, SPP = user
  csrci sstatus, SIE
  CHECKR s8, s7, 42

  // ---- 4. delegated exceptions from supervisor mode ----
  SERVICE 8, (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5) | (1 << 8)
  ILL  1, 43, .word, 0           // to supervisor mode now
  CHECK_BITS s5, SPP, SPP, 44    // from supervisor mode
  ILL  1, 45, csrr, a0, mstatus
t_sbrk:
  ebreak
  TRAP 1, 3, t_sbrk, 46
  addi t0, s3, 2
t_smis:
  lw   a0, 0(t0)
  TRAP 1, 4, t_smis, 47
  CHECKR s11, t0, 48             // stval: the address
  li   t0, 0x20000000
t_sacc:
  lw   a0, 0(t0)
  TRAP 1, 5, t_sacc, 49
  CHECKR s11, t0, 50
  addi t0, s3, 2
t_sst:
  sw   a0, 0(t0)                 // not delegated: machine mode
  TRAP 3, 6, t_sst, 51
  CHECK_BITS s5, MPP, MPP_S, 52

  // ---- 5. user mode, entered with sret ----
  li   t0, SPP
  csrc sstatus, t0
  la   t0, user
  csrw sepc, t0
  sret
user:
t_uecall:
  ecall
  TRAP 1, 8, t_uecall, 53        // delegated: supervisor mode
  CHECK_BITS s5, SPP, 0, 54      // from user mode
  ILL  1, 55, csrr, a0, sstatus
  ILL  1, 56, csrr, a0, sscratch
  ILL  1, 57, sret
  ILL  1, 58, sfence.vma
  ILL  1, 59, wfi
  ILL  1, 60, csrr, a0, cycle    // mcounteren allows it, scounteren does not
t_ubrk:
  ebreak
  TRAP 1, 3, t_ubrk, 61
  addi t0, s3, 2
t_ust:
  sw   a0, 0(t0)                 // not delegated: machine mode
  TRAP 3, 6, t_ust, 62
  CHECK_BITS s5, MPP, 0, 63
  li   t0, 0x5a5a
  sw   t0, 0(s3)
  lw   a0, 0(s3)
  CHECK a0, 0x5a5a, 64
  bne  zero, zero, .+288         // its top bits and rd field are those of sfence.vma
  CHECKR s8, s7, 97              // a branch all the same: no trap

  // ---- 6. a fetch from nowhere in user mode ----
  li   t0, 4                     // the word there would be an mscratch write
t_ufetch:
  jalr ra, 0(t0)
  addi s7, s7, 1
  li   gp, 65
  bne  s8, s7, fail
  CHECK s6, 3, 66
  CHECK s9, 1, 67
  CHECK s10, 4, 68
  CHECK s11, 4, 69               // mtval: the address, not the bits
  CHECK_BITS s5, MPP, 0, 70

  // back to supervisor mode
  li   a7, 10
  la   a0, super2
  ecall
  j    fail
super2:
  addi s7, s7, 1
  csrci sstatus, SIE             // the handler's sret left SIE = SPIE = 1

  // ---- 7. supervisor interrupts ----
  SERVICE 9, 0x222               // mideleg: all three
  li   t0, 0x222
  csrw sie, t0
  csrsi sip, SSIP                // pending, but SIE = 0
  nop
  CHECKR s8, s7, 71
  csrsi sstatus, SIE
i_ssip:
  nop
  TRAP 1, 0x80000001, i_ssip, 72
  CHECK_BITS s5, SPP | SPIE | SIE, SPP | SPIE, 73
  csrr a0, sstatus
  CHECK_BITS a0, SIE, SIE, 74    // sret: SIE = SPIE
  csrci sstatus, SIE
  // all three at once: SEI, SSI, STI
  li   t0, 0x222
  csrw sie, t0
  csrsi sip, SSIP
  SERVICE 6, 0x220               // machine mode raises STIP and SEIP
  mv   s4, s3
  csrsi sstatus, SIE
i_three:
  nop
  li   s4, 0
  addi s7, s7, 2                 // SEI and SSI came first ...
  TRAP 1, 0x80000005, i_three, 75   // ... STI last, at the same instruction
  lw   a0, 0(s3)
  CHECK a0, 0x80000009, 77
  lw   a0, 4(s3)
  CHECK a0, 0x80000001, 78
  lw   a0, 8(s3)
  CHECK a0, 0x80000005, 79
  csrci sstatus, SIE
  SERVICE 7, 0x220
  // in user mode a delegated interrupt is taken even with SIE = 0
  csrsi sie, SSIP
  csrsi sip, SSIP                // pending; SIE = 0
  li   t0, SPP | SPIE
  csrc sstatus, t0               // sret: user mode, SIE = SPIE = 0
  la   t0, user2
  csrw sepc, t0
  sret
user2:
i_user:
  nop
  TRAP 1, 0x80000001, i_user, 80
  CHECK_BITS s5, SPP | SIE, 0, 81
  li   a7, 10
  la   a0, super3
  ecall
  j    fail
super3:
  addi s7, s7, 1
  csrci sstatus, SIE
  // not delegated: taken in machine mode from supervisor mode, although MIE = 0
  SERVICE 9, 0                   // mideleg = 0
  SERVICE 12, STIP               // mie.STIE
  li   a7, 6
  li   a0, STIP
  ecall                          // machine mode raises STIP: taken on the way back
i_stip:
  addi s7, s7, 1
  TRAP 3, 0x80000005, i_stip, 82
  CHECK_BITS s5, MPP | 0x8, MPP_S, 83   // from supervisor mode, MIE = 0
  SERVICE 13, STIP

  // ---- 8. vectored mode, and delegated interrupts in machine mode ----
  la   a0, machine
  li   a7, 3
  ecall
  j    fail
machine:
  addi s7, s7, 1
  csrw medeleg, zero
  li   t0, SSIP
  csrw mideleg, t0
  csrw mie, t0
  csrsi mip, SSIP
  csrsi mstatus, 0x8             // MIE = 1, but SSI is delegated: never in machine mode
  nop
  nop
  CHECKR s8, s7, 84
  la   t0, m_vec + 1
  csrw mtvec, t0
  csrw mideleg, zero             // not delegated any more: taken at once, at base + 4
i_mvec:
  nop
  TRAP 3, 0x80000001, i_mvec, 85
  CHECK s1, 1, 86
t_mvec:
  ecall                          // an exception: base
  TRAP 3, 11, t_mvec, 87
  CHECK s1, 1, 88
  csrci mstatus, 0x8
  la   t0, m_handler
  csrw mtvec, t0
  li   t0, SSIP
  csrw mideleg, t0
  la   t0, s_vec + 1
  csrw stvec, t0

  // ---- 9. sret from machine mode ----
  li   t0, SPIE
  csrc sstatus, t0               // sret: SIE = SPIE = 0 ...
  li   t0, SPP
  csrs sstatus, t0               // ... in supervisor mode
  li   t0, MPRV
  csrs mstatus, t0
  la   t0, super4
  csrw sepc, t0
  sret
super4:
  csrr a0, sstatus
  CHECK_BITS a0, SPIE | SIE, SPIE, 96    // sret: SIE = SPIE (0), then SPIE = 1
  csrsi sip, SSIP                // SSIE is still on: SIE = 1 lets it in
  csrsi sstatus, SIE
i_svec:
  nop
  TRAP 1, 0x80000001, i_svec, 89
  CHECK s1, 2, 90                // through slot 1 of the supervisor table
  csrci sstatus, SIE
t_svec:
  ebreak                         // not delegated now: machine mode
  TRAP 3, 3, t_svec, 91
  CHECK_BITS s5, MPP | MPRV, MPP_S, 92   // sret cleared MPRV
  SERVICE 8, 1 << 3              // breakpoints to supervisor mode: base of the table
t_svec2:
  ebreak
  TRAP 1, 3, t_svec2, 93
  CHECK s1, 2, 94

  la   a0, done
  li   a7, 3
  ecall
  j    fail
done:
  addi s7, s7, 1
  CHECKR s8, s7, 95

  // these depend on the clock
  li   a1, 0
  li   a2, 0
  li   a3, 0
  j    pass

  TEST_END

// Machine-mode trap handler. Services (an ecall from supervisor or user mode with a7 = n):
//   1 mcounteren = a0     3 continue in machine mode at a0
//   4 mstatus |= a0       5 mstatus &= ~a0      6 mip |= a0        7 mip &= ~a0
//   8 medeleg = a0        9 mideleg = a0       12 mie |= a0       13 mie &= ~a0
  .balign 4
m_handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  csrr s5, mstatus
  li   s6, 3
  addi s8, s8, 1
  beqz s4, 1f
  sw   s9, 0(s4)
  addi s4, s4, 4
1:
  bltz s9, m_irq
  li   tp, 1
  beq  s9, tp, m_fetch
  beqz a7, m_next
  li   tp, 8
  beq  s9, tp, m_service
  li   tp, 9
  bne  s9, tp, m_next
m_service:
  li   tp, 1
  bne  a7, tp, 1f
  csrw mcounteren, a0
1:
  li   tp, 3
  bne  a7, tp, 1f
  csrw mepc, a0
  li   tp, MPP
  csrs mstatus, tp
  li   a7, 0
  mret
1:
  li   tp, 4
  bne  a7, tp, 1f
  csrs mstatus, a0
1:
  li   tp, 5
  bne  a7, tp, 1f
  csrc mstatus, a0
1:
  li   tp, 6
  bne  a7, tp, 1f
  csrs mip, a0
1:
  li   tp, 7
  bne  a7, tp, 1f
  csrc mip, a0
1:
  li   tp, 8
  bne  a7, tp, 1f
  csrw medeleg, a0
1:
  li   tp, 9
  bne  a7, tp, 1f
  csrw mideleg, a0
1:
  li   tp, 12
  bne  a7, tp, 1f
  csrs mie, a0
1:
  li   tp, 13
  bne  a7, tp, m_next
  csrc mie, a0
m_next:
  addi tp, s10, 4
  csrw mepc, tp
  li   a7, 0
  mret
m_fetch:
  csrw mepc, ra
  mret
m_irq:
  li   tp, 1
  sll  tp, tp, s9                // the cause's bit
  csrc mip, tp
  mret

// Supervisor-mode trap handler. Service: an ecall from user mode with a7 = 10 continues in
// supervisor mode at a0.
  .balign 4
s_handler:
  csrr s9, scause
  csrr s10, sepc
  csrr s11, stval
  csrr s5, sstatus
  li   s6, 1
  addi s8, s8, 1
  beqz s4, 1f
  sw   s9, 0(s4)
  addi s4, s4, 4
1:
  bltz s9, s_irq
  li   tp, 8
  bne  s9, tp, s_next
  li   tp, 10
  bne  a7, tp, s_next
  csrw sepc, a0
  li   tp, SPP
  csrs sstatus, tp
  li   a7, 0
  sret
s_next:
  addi tp, s10, 4
  csrw sepc, tp
  sret
s_irq:
  li   tp, 1
  sll  tp, tp, s9
  csrc sip, tp                   // only SSIP is writable here ...
  csrc sie, tp                   // ... so the others are masked
  sret

// Vector tables (section 8): base + 4 x cause. Slot 1 counts in s1; slots that must not be
// used fail.
  .balign 64
m_vec:
  j    m_handler                 // exceptions
  j    m_vec1
  .rept 10
  j    fail
  .endr
m_vec1:
  addi s1, s1, 1
  j    m_handler

  .balign 64
s_vec:
  j    s_handler
  j    s_vec1
  .rept 10
  j    fail
  .endr
s_vec1:
  addi s1, s1, 1
  j    s_handler
