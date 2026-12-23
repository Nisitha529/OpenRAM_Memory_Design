// test_fault.S - access faults (TRAP-7, milestone 3): loads, stores and atomics to
// addresses with nothing behind them, and instructions fetched from there. Everything here
// behaves the same on Spike, so sim/run.sh spike compares it instruction by instruction.
//
//   1  loads (lw, lh, lhu, lb, lbu) from empty places all over the map: cause 5,
//      mtval = the address, rd not written
//   2  stores (sw, sh, sb): cause 7, mtval = the address, and nothing is written: the RAM
//      word with the same low address bits keeps its value, so no address bit was dropped
//   3  lr.w: cause 5; amo*.w and sc.w: cause 7 (sc.w even without a reservation, as on
//      Spike); rd not written, nothing written
//   4  misaligned and empty: the misalignment is reported (cause 4 or 6), as on Spike
//   5  the first and last words of RAM work, the words just outside fault
//   6  a device (the CLINT's mtimecmp) can be written and read
//   7  rule 3: a store right behind a faulting load, and a load right behind a faulting
//      store, are dropped with it (the handler skips them; they change nothing)
//   8  instruction fetch: a jump to an empty address traps with cause 1, mepc = mtval =
//      that address; code in the last two words of RAM runs, then the fetch behind them
//      faults at 0x8400_0000
//
// The handler counts traps in s8 and saves mcause (s9), mepc (s10) and mtval (s11). It
// returns behind the trapping instruction, or to s6 if s6 is not 0 (then clears it), or for
// an instruction fetch fault (cause 1) to ra, where the jump came from.
#include "common.h"

#define BUF      (RAM_BASE + 0x20000)
#define MTIMECMP 0x02004000

// one more trap: this cause, at this label, with this mtval
.macro FAULT cause, where, tval, num
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \cause
  bne  s9, t6, fail
  la   t6, \where
  bne  s10, t6, fail
  li   t6, \tval
  bne  s11, t6, fail
.endm

// a load from an empty address: cause 5, and its rd (a0) keeps 0x55
.macro LOAD_FAULT insn, addr, num
  li   t0, \addr
  li   a0, 0x55
7001: \insn a0, 0(t0)
  FAULT 5, 7001b, \addr, \num
  CHECK a0, 0x55, \num
.endm

// a store to an empty address: cause 7, and the RAM word BUF keeps its value
.macro STORE_FAULT insn, addr, num
  li   t0, \addr
  li   t1, 0xdeadbeef
7001: \insn t1, 0(t0)
  FAULT 7, 7001b, \addr, \num
  lw   a1, 0(s3)
  CHECK a1, 0x5a5a5a5a, \num
.endm

  .section .text.init
  .globl _start
_start:
  li   s3, BUF
  li   s6, 0
  li   s7, 0
  li   s8, 0
  la   t0, handler
  csrw mtvec, t0
  li   t0, 0x5a5a5a5a
  sw   t0, 0(s3)                 // sentinel: no faulting store may change it

  // ---- 1. loads from empty places ----
  LOAD_FAULT lw,  0x00010000, 1  // below the CLINT
  LOAD_FAULT lw,  0x02010000, 2  // just past the CLINT
  LOAD_FAULT lw,  0x20000000, 3
  LOAD_FAULT lw,  0x40002000, 4  // just past the accelerator
  LOAD_FAULT lw,  0x40010008, 5  // just past SYSCTRL
  LOAD_FAULT lw,  0x7ffffffc, 6  // just below RAM
  LOAD_FAULT lw,  0x84000000, 7  // just above RAM
  LOAD_FAULT lw,  0xfffffffc, 8
  LOAD_FAULT lh,  0x00020002, 9
  LOAD_FAULT lhu, 0x84020000, 10
  LOAD_FAULT lb,  0x00020003, 11
  LOAD_FAULT lbu, 0xa0020001, 12

  // ---- 2. stores to empty places: nothing written ----
  STORE_FAULT sw, 0x00020000, 13  // BUF without its top bit
  STORE_FAULT sw, 0x84020000, 14  // BUF + 64 MB
  STORE_FAULT sw, 0xc0020000, 15
  STORE_FAULT sh, 0x84020002, 16
  STORE_FAULT sb, 0x04020001, 17

  // ---- 3. atomics to an empty place ----
  li   t0, 0x84020000
  li   a0, 0x55
t_lr:
  lr.w a0, (t0)
  FAULT 5, t_lr, 0x84020000, 18
  CHECK a0, 0x55, 18
  li   t1, 0x77
t_amo:
  amoswap.w a0, t1, (t0)
  FAULT 7, t_amo, 0x84020000, 19
  CHECK a0, 0x55, 19
t_amoadd:
  amoadd.w a0, t1, (t0)
  FAULT 7, t_amoadd, 0x84020000, 20
  CHECK a0, 0x55, 20
t_sc:
  sc.w a0, t1, (t0)              // no reservation, but it still checks its address
  FAULT 7, t_sc, 0x84020000, 21
  CHECK a0, 0x55, 21
  lw   a1, 0(s3)
  CHECK a1, 0x5a5a5a5a, 22

  // ---- 4. misaligned and empty: the misalignment is reported ----
  li   t0, 0x20000001
t_mis_ld:
  lw   a0, 0(t0)
  FAULT 4, t_mis_ld, 0x20000001, 23
t_mis_st:
  sh   a0, 0(t0)
  FAULT 6, t_mis_st, 0x20000001, 24
t_mis_amo:
  amoadd.w a0, t1, (t0)
  FAULT 6, t_mis_amo, 0x20000001, 25

  // ---- 5. the edges of RAM ----
  li   t0, 0x80000000
  lw   a0, 0(t0)                 // the first word of RAM: this program's first instruction
  la   t2, _start
  lw   a1, 0(t2)
  CHECKR a0, a1, 26
  li   t0, 0x83fffff0
  li   t1, 0x12345678
  sw   t1, 12(t0)                // the last word of RAM
  lw   a0, 12(t0)
  CHECK a0, 0x12345678, 27
  CHECKR s8, s7, 28              // no trap so far in this section
  li   t0, 0x84000000
t_edge:
  sw   t1, 0(t0)
  FAULT 7, t_edge, 0x84000000, 29

  // ---- 6. a device works: the CLINT's mtimecmp ----
  li   t0, MTIMECMP
  li   t1, -1
  sw   t1, 0(t0)
  sw   t1, 4(t0)
  CHECKR s8, s7, 30

  // ---- 7. rule 3: the access right behind a faulting one is dropped with it ----
  li   t0, 0x20000000
  li   t1, 0x11111111
  la   s6, 1f                    // the handler skips the store as well
t_r3a:
  lw   a0, 0(t0)                 // faults ...
  sw   t1, 0(s3)                 // ... so this store must not happen
1:
  FAULT 5, t_r3a, 0x20000000, 31
  lw   a1, 0(s3)
  CHECK a1, 0x5a5a5a5a, 31
  li   a1, 0x66
  la   s6, 2f
t_r3b:
  sw   t1, 0(t0)                 // faults ...
  lw   a1, 0(s3)                 // ... so this load must not write a1
2:
  FAULT 7, t_r3b, 0x20000000, 32
  CHECK a1, 0x66, 32

  // ---- 8. instruction fetch ----
  li   t0, 0x20030000            // (whatever the fetch returns there must not matter: the
t_jump:                          //  word with the same low address bits in RAM is 0, illegal)
  jalr ra, 0(t0)                 // the fetch faults; the handler comes back here + 4
  addi s7, s7, 1
  li   gp, 33
  bne  s8, s7, fail
  CHECK s9, 1, 33                // cause 1, not 2
  li   t6, 0x20030000
  CHECKR s10, t6, 34             // mepc: the address it could not fetch
  CHECKR s11, t6, 35             // mtval: the same
  li   t0, 0x83fffff8            // two instructions at the end of RAM
  li   t1, 0x00150513            // addi a0, a0, 1
  sw   t1, 0(t0)
  sw   t1, 4(t0)
  fence.i
  li   a0, 0
  jalr ra, 0(t0)                 // runs both, then the fetch at 0x8400_0000 faults
  addi s7, s7, 1
  li   gp, 36
  bne  s8, s7, fail
  CHECK s9, 1, 36
  li   t6, 0x84000000
  CHECKR s10, t6, 37
  CHECKR s11, t6, 38
  CHECK a0, 2, 39                // both instructions ran
  j    pass

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  addi s8, s8, 1
  li   tp, 1
  bne  s9, tp, 1f
  csrw mepc, ra                  // instruction fetch: back to where the jump came from
  mret
1:
  beqz s6, 2f
  csrw mepc, s6
  li   s6, 0
  mret
2:
  addi tp, s10, 4
  csrw mepc, tp
  mret
