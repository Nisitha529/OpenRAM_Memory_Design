// test_irq.S - interrupts (TRAP-6) and the CLINT (SOC-1).
//
//   1  CLINT registers: mtimecmp after reset, writing and reading back, mtime counts,
//      msip; the time and timeh CSRs read mtime
//   2  mip shows MSIP and MTIP; with mstatus.MIE = 0 nothing is taken
//   3  setting MIE while a timer interrupt is pending: taken on the very next
//      instruction, with mcause, mepc, mtval and mstatus (MPIE = 1, MIE = 0) as the
//      specification says; MIE = 1 again after mret
//      ... and on an illegal instruction: mtval = 0 for the interrupt, the instruction's
//      bits for the exception that follows
//   4  mie.MTIE = 0 masks the timer; setting MTIE: taken on the next instruction
//   5  software interrupt (msip): cause 3; the handler clears it
//   6  both pending: the software interrupt first, then the timer
//   7  a counting loop with an interrupt every 300 cycles: the count is exact, so every
//      interrupted instruction ran exactly once after the return
//   8  divides with interrupts: an interrupt that hits a running divide cancels it, and
//      the divide runs again (rule 6); every result is right
//   9  amoadd.w and an lr.w / sc.w loop with interrupts: both counts are exact
//  10  no instruction between csrci mstatus, MIE (interrupts off) and csrsi (on) is ever
//      interrupted
//  11  wfi with interrupts off does nothing
//  12  user mode: a machine interrupt is taken although mstatus.MIE = 0, on the very first
//      instruction in user mode; an ecall from user mode brings the test back to machine mode
//
// The handler counts traps in s8 and saves mcause (s9), mepc (s10), mtval (s11) and
// mstatus at entry (s5). If s4 is not 0 it logs mcause there (s4 += 4). It silences the
// interrupt it took: msip = 0 for software; for the timer mtimecmp = largest (s6 = 0), or
// the next interrupt s7 cycles later (s6 = 1). It counts interrupts that hit a guarded
// instruction of section 10 in s2, and interrupts that hit a divide in a6. tp and t5 are
// its own. Registers that depend on timing are cleared at the end, so the final
// registers are the same with perfect memory and on the real caches.
#include "common.h"

#define BUF       (RAM_BASE + 0x20000)
#define CLINT     0x02000000
#define MTIMECMP  0x02004000          // low word; the high word is at +4
#define MTIME     0x0200bff8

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
  li   s2, 0
  li   s4, 0
  li   s6, 0
  li   s7, 300
  li   s8, 0
  li   a6, 0
  li   sp, 0                     // the handler keeps the longest delay here
  la   t0, handler
  csrw mtvec, t0
  li   t0, MTIMECMP
  li   t1, MTIME
  li   t2, CLINT                 // msip

  // ---- 1. CLINT registers ----
  lw   a0, 0(t0)
  CHECK a0, -1, 1                // mtimecmp starts at its largest value
  lw   a0, 4(t0)
  CHECK a0, -1, 2
  li   a1, 0x12345678
  sw   a1, 0(t0)
  lw   a0, 0(t0)
  CHECK a0, 0x12345678, 3
  lw   a0, 0(t1)
  nop
  nop
  lw   a1, 0(t1)
  sub  a2, a1, a0
  CHECK_RANGE a2, 1, 400, 4      // mtime counts clock cycles
  lw   a0, 4(t1)
  CHECK a0, 0, 5                 // the run is far shorter than 2^32 cycles
  li   a1, 1
  sw   a1, 0(t2)
  lw   a0, 0(t2)
  CHECK a0, 1, 6
  li   a1, 0x40000000
  csrw mcycle, a1                // the cycle counter far from mtime: time must follow mtime
  lw   a1, 0(t1)                 // time and timeh read mtime (PRIV-6)
  csrr a2, time
  lw   a3, 0(t1)
  sub  a4, a2, a1
  CHECK_RANGE a4, 1, 400, 44     // after the first load ...
  sub  a4, a3, a2
  CHECK_RANGE a4, 1, 400, 45     // ... and before the second
  csrr a2, timeh
  lw   a3, 4(t1)
  CHECKR a2, a3, 46
  li   a2, 0                     // these depend on the clock
  li   a3, 0
  li   a4, 0

  // ---- 2. mip; nothing is taken while MIE = 0 ----
  nop
  nop
  csrr a0, mip
  li   t3, 0x888
  and  a0, a0, t3
  CHECK a0, 0x8, 7               // MSIP
  sw   zero, 0(t2)               // msip = 0
  sw   zero, 0(t0)
  sw   zero, 4(t0)               // mtimecmp = 0: the timer interrupt is pending
  nop
  nop
  nop
  csrr a0, mip
  li   t3, 0x888
  and  a0, a0, t3
  CHECK a0, 0x80, 8              // MTIP
  li   t3, 0x888
  csrw mie, t3                   // all three enabled, but MIE is still 0
  nop
  nop
  nop
  nop
  CHECK s8, 0, 9

  // ---- 3. setting MIE: taken on the next instruction ----
  csrsi mstatus, 8
t_mie:
  nop
  CHECK s8, 1, 10
  CHECK s9, 0x80000007, 11       // machine timer interrupt
  la   t3, t_mie
  CHECKR s10, t3, 12             // mepc: the instruction it was taken on
  CHECK s11, 0, 13
  CHECK s5, 0x1880, 14           // in the handler: MPIE = 1, MIE = 0
  csrr a0, mstatus
  CHECK a0, 0x0088, 15           // after mret: MIE = 1 again, MPP = user (least privileged)
  csrci mstatus, 8
  sw   zero, 4(t0)               // timer pending again
  addi s4, s3, 0x180             // log the causes
  nop
  nop
  nop
  csrsi mstatus, 8
t_ill:
  .word 0xffffffff               // interrupted first, then an illegal instruction
  li   s4, 0
  CHECK s8, 3, 35
  lw   a0, 0x180(s3)
  CHECK a0, 0x80000007, 36
  lw   a0, 0x184(s3)
  CHECK a0, 2, 37
  lw   a0, 0x188(s3)             // mtval of the interrupt
  CHECK a0, 0, 38
  lw   a0, 0x18c(s3)             // mtval of the exception
  CHECK a0, 0xffffffff, 39
  li   s8, 1                     // the counts below go on as before

  // ---- 4. mie.MTIE masks the timer ----
  li   t3, 0x80
  csrc mie, t3                   // MTIE = 0
  sw   zero, 4(t0)               // mtimecmp = 0 again: pending
  nop
  nop
  nop
  nop
  nop
  nop
  CHECK s8, 1, 16
  li   t3, 0x80
  csrs mie, t3                   // MTIE = 1
t_mtie:
  nop
  CHECK s8, 2, 17
  la   t3, t_mtie
  CHECKR s10, t3, 18

  // ---- 5. software interrupt ----
  li   a1, 1
  sw   a1, 0(t2)                 // msip = 1
t_msip:
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
t_msip_end:
  CHECK s8, 3, 19
  CHECK s9, 0x80000003, 20       // machine software interrupt
  li   gp, 21
  la   t3, t_msip
  bltu s10, t3, fail
  la   t3, t_msip_end
  bgeu s10, t3, fail
  lw   a0, 0(t2)
  CHECK a0, 0, 22                // the handler cleared msip

  // ---- 6. both pending: software first ----
  addi s4, s3, 0x100             // log the causes
  csrci mstatus, 8
  li   a1, 1
  sw   a1, 0(t2)                 // software ...
  sw   zero, 4(t0)               // ... and timer
  nop
  nop
  nop
  nop
  csrsi mstatus, 8
  nop
  nop
  nop
  nop
  CHECK s8, 5, 23
  lw   a0, 0x100(s3)
  CHECK a0, 0x80000003, 24
  lw   a0, 0x104(s3)
  CHECK a0, 0x80000007, 25
  li   s4, 0

  // ---- 7. a counting loop with interrupts ----
  li   s6, 1                     // from now on the handler arms the next interrupt
  lw   a0, 0(t1)
  addi a0, a0, 200
  sw   a0, 0(t0)
  sw   zero, 4(t0)               // the first one in 200 cycles
  mv   t4, s8
  li   sp, 0
  li   a2, 0
  li   a3, 0
  li   a4, 2000
1:
  addi a2, a2, 1
  addi a3, a3, 3
  bne  a2, a4, 1b
  CHECK a2, 2000, 26
  CHECK a3, 6000, 27
  sub  t4, s8, t4
  CHECK_RANGE t4, 3, 1000, 28    // it really was interrupted
  mv   ra, sp                    // the longest delay of an interrupt here (the handler measures it)
  li   sp, 0

  // ---- 8. divides with interrupts (rule 6) ----
  li   s0, 1000000007
  li   s1, 12345
  li   a2, 0
  li   a6, 0
2:
  div  a3, s0, s1
  div  a4, s0, s1
  rem  a5, s0, s1
  li   gp, 29
  li   t6, 81004
  bne  a3, t6, fail
  bne  a4, t6, fail
  li   t6, 5627
  bne  a5, t6, fail
  addi a2, a2, 1
  li   t6, 60
  bne  a2, t6, 2b
  CHECK_RANGE a6, 1, 1000, 30    // some interrupts hit a running divide
  li   t3, RAM_BASE + 0x3ff10    // (printed by the testbench as Perf[0], Perf[1])
  sw   ra, 0(t3)
  sw   sp, 4(t3)

  // ---- 9. atomics with interrupts ----
  addi t4, s3, 0x200
  addi a7, s3, 0x204
  sw   zero, 0(t4)
  sw   zero, 0(a7)
  li   a2, 0
  li   t3, 1
3:
  amoadd.w zero, t3, (t4)
4:
  lr.w a3, (a7)
  addi a3, a3, 1
  sc.w a4, a3, (a7)
  bnez a4, 4b
  addi a2, a2, 1
  li   t6, 300
  bne  a2, t6, 3b
  lw   a0, 0(t4)
  CHECK a0, 300, 31
  lw   a0, 0(a7)
  CHECK a0, 300, 32

  // ---- 10. interrupts off means off ----
  li   s2, 0
  li   a2, 0
5:
  csrci mstatus, 8
guard_start:                     // from here to guard_end MIE = 0
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  addi a3, a3, 1
  csrsi mstatus, 8               // runs with MIE = 0 too
guard_end:
  addi a2, a2, 1
  li   t6, 150
  bne  a2, t6, 5b
  CHECK s2, 0, 33

  // ---- 11. wfi with interrupts off ----
  csrci mstatus, 8
  li   s6, 0
  li   a0, -1
  sw   a0, 4(t0)                 // no more timer interrupts
  wfi
  wfi
  li   a0, 7
  CHECK a0, 7, 34

  // ---- 12. user mode: machine interrupts are always on ----
  li   t3, 0x80
  csrw mie, t3                   // MTIE only; MIE is 0
  sw   zero, 0(t0)
  sw   zero, 4(t0)               // mtimecmp = 0: the timer interrupt is pending
  addi s4, s3, 0x1c0             // log the causes
  mv   t4, s8
  li   t3, 0x1880
  csrc mstatus, t3               // MPP = user, MPIE = 0: MIE stays 0 in user mode
  la   t3, t_user
  csrw mepc, t3
  mret
t_user:
  nop                            // the interrupt is taken here, in user mode
  ecall                          // back to machine mode (the handler sees cause 8)
  li   s4, 0
  sub  t4, s8, t4
  CHECK t4, 2, 40                // the interrupt and the ecall, nothing else
  lw   a0, 0x1c0(s3)
  CHECK a0, 0x80000007, 41       // first the timer interrupt
  lw   a0, 0x1c4(s3)
  CHECK a0, 8, 42                // then the ecall, from user mode
  csrr a0, mstatus               // machine mode again: this CSR works
  CHECK a0, 0x80, 43             // MPIE = 1, MIE = 0, MPP = user after the mret

  // these depend on when the interrupts came
  li   ra, 0
  li   sp, 0
  li   s2, 0
  li   s5, 0
  li   s8, 0
  li   s9, 0
  li   s10, 0
  li   s11, 0
  li   a0, 0
  li   a1, 0
  li   a6, 0
  li   tp, 0
  li   t5, 0
  j    pass

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  csrr s5, mstatus
  addi s8, s8, 1
  beqz s4, 1f
  sw   s9, 0(s4)
  sw   s11, 8(s4)                // and mtval, two words further
  addi s4, s4, 4
1:
  bltz s9, 2f
  addi tp, s10, 4                // an exception: return behind it ...
  csrw mepc, tp
  li   t5, 8
  bne  s9, t5, 8f
  li   t5, 0x1800                // ... in machine mode after an ecall from user mode
  csrs mstatus, t5
8:
  mret
2:
  li   tp, MTIME                 // how long after mtimecmp did it come? (longest in sp)
  lw   tp, 0(tp)
  li   t5, MTIMECMP
  lw   t5, 0(t5)
  sub  tp, tp, t5
  bgeu sp, tp, 7f
  mv   sp, tp
7:
  la   t5, guard_start           // section 10: a guarded instruction interrupted?
  bltu s10, t5, 3f
  la   t5, guard_end
  bgeu s10, t5, 3f
  addi s2, s2, 1
3:
  lw   tp, 0(s10)                // section 8: did it hit a divide?
  li   t5, 0xfe00707f
  and  tp, tp, t5
  li   t5, 0x02004033
  bne  tp, t5, 4f
  addi a6, a6, 1
4:
  andi t5, s9, 15
  addi t5, t5, -3
  bnez t5, 5f
  li   tp, CLINT
  sw   zero, 0(tp)               // software interrupt: clear msip
  mret
5:
  li   tp, MTIMECMP
  bnez s6, 6f
  li   t5, -1
  sw   t5, 4(tp)                 // timer: no more
  mret
6:
  li   t5, MTIME
  lw   t5, 0(t5)
  add  t5, t5, s7
  sw   t5, 0(tp)                 // timer: the next one s7 cycles from now
  sw   zero, 4(tp)
  mret
