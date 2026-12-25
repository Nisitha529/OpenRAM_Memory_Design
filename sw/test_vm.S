// test_vm.S - Sv32 translation of loads, stores and atomics (milestone 5, step 5b). No
// devices, so sim/run.sh spike compares it with Spike instruction by instruction.
//
// Most checks run in machine mode with MPRV = 1: loads and stores are then translated as
// in the mode in MPP (supervisor or user), while instructions are fetched untranslated.
// Sections 9 and 10 run real supervisor and user code on identity-mapped pages.
//
//   1  translation of 4 KB pages (two levels) and of a 4 MB megapage; a store lands at the
//      physical address
//   2  user pages: supervisor mode only with SUM; user mode (MPP = 00) only on them
//   3  permissions: read-only, execute-only (loads only with MXR), D = 0 (stores fault until
//      software sets D), A = 0 (every access faults until software sets A)
//   4  bad entries: V = 0, W without R (at both levels), a pointer at level 0, a misaligned
//      megapage, a pointer with A set: page faults; a level-0 table outside RAM and a
//      megapage above 4 GB: access faults. mtval is the virtual address; rd is unchanged
//   5  atomics: amoadd.w and sc.w need W (store faults), lr.w needs R (load fault); a
//      misaligned access on an invalid page reports the misalignment
//   6  12 pages in turn, twice: more than the TLB holds
//   7  a changed entry is seen after sfence.vma, and after a satp write
//   8  no translation: satp off, or MPP = 11
//   9  supervisor mode with paging: identity-mapped code, loads and stores translated, a
//      user page without SUM faults (to machine mode)
//  10  user mode on its own user page: user data works, supervisor data faults; a fetch from a
//      supervisor page faults
//  11  instruction fetches (supervisor mode): through a megapage alias; page faults for no X,
//      a user page, an invalid entry, A = 0; an access fault for a page above 4 GB; a changed
//      entry is seen after sfence.vma. mtval is the virtual target
//  12  page boundaries, with both TLBs empty: a load near the end of a page reaches execute
//      while the next page's entry is being walked (it must wait for the data port); a jump in
//      the last word of a page whose next page is not mapped (fetch must follow the jump)
//
// The handler counts traps in s8 and saves mcause (s9), mepc (s10) and mtval (s11); it
// returns behind the instruction, or to ra after a fetch fault (cause 12 or 1). An ecall with
// a7 = 3 continues in machine mode at a0.
// s6 holds the MPP bits the MPRV checks use: a trap's mret leaves MPP = 00, so the check
// macros put s6 back.
#include "common.h"

#define MPP     0x1800
#define MPP_S   0x0800
#define MPRV    0x20000
#define SUM     0x40000
#define MXR     0x80000

#define L1      0x80030000            // level-1 table
#define L0      0x80031000            // level-0 table for VA 0x80400000 - 0x807fffff
#define L0ID    0x80036000            // level-0 table: identity map of the first 256 KB
#define D1      0x80032000            // data pages
#define D2      0x80033000
#define CAP     0x80020000            // 12 pages for section 6
#define NOWHERE 0x00010000            // nothing there

#define V 0x01
#define R 0x02
#define W 0x04
#define X 0x08
#define U 0x10
#define A 0x40
#define D 0x80
#define PTE(pa, fl) ((((pa) >> 12) << 10) | (fl))
#define VA(i)   (0x80400000 + (i) * 0x1000)     // page i of the L0 table

// one page-table entry: table[idx] = value
.macro SETPTE table, idx, value
  li   t0, \table + (\idx) * 4
  li   t1, \value
  sw   t1, 0(t0)
.endm

// MPP for the MPRV checks (s6), and in mstatus now
.macro SETMPP bits
  li   s6, \bits
  li   t0, MPP
  csrc mstatus, t0
  csrs mstatus, s6
.endm

// a load that works
.macro LOAD_OK num, va, expect
  li   t0, \va
  lw   a0, 0(t0)
  CHECK a0, \expect, \num
  CHECKR s8, s7, \num
.endm

// a store that works, read back
.macro STORE_OK num, va, value
  li   t0, \va
  li   t1, \value
  sw   t1, 0(t0)
  lw   a0, 0(t0)
  CHECK a0, \value, \num
  CHECKR s8, s7, \num
.endm

// a jump to a1 that faults while fetching: this cause, mepc = mtval = a1; the handler
// returns to ra, behind the jump
.macro FETCH_FAULT num, cause
  jalr ra, 0(a1)
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \cause
  bne  s9, t6, fail
  bne  s10, a1, fail
  bne  s11, a1, fail
.endm

// an access that traps with this cause, mtval = va, rd unchanged; MPP restored
.macro FAULT num, cause, va, insn, args:vararg
  li   a0, 0x55
  li   t0, \va
  li   t1, 0x77
7001: \insn \args
  addi s7, s7, 1
  li   gp, \num
  bne  s8, s7, fail
  li   t6, \cause
  bne  s9, t6, fail
  la   t6, 7001b
  bne  s10, t6, fail
  li   t6, \va
  bne  s11, t6, fail
  li   t6, 0x55
  bne  a0, t6, fail
  li   t6, MPP
  csrc mstatus, t6
  csrs mstatus, s6
.endm

  .section .text.init
  .globl _start
_start:
  li   s7, 0
  li   s8, 0
  li   a7, 0
  la   t0, handler
  csrw mtvec, t0

  // ---- page tables and data, written physically ----
  li   t0, L1                    // clear the three tables
  li   t1, L1 + 0x1000
1:
  sw   zero, 0(t0)
  addi t0, t0, 4
  bne  t0, t1, 1b
  li   t0, L0
  li   t1, L0 + 0x1000
1:
  sw   zero, 0(t0)
  addi t0, t0, 4
  bne  t0, t1, 1b
  li   t0, L0ID                  // identity map of 0x80000000 - 0x8003ffff: supervisor pages
  li   t1, PTE(0x80000000, V | R | W | X | A | D)
  li   t2, 64
1:
  sw   t1, 0(t0)
  addi t0, t0, 4
  addi t1, t1, 0x400             // next physical page
  addi t2, t2, -1
  bnez t2, 1b
  li   t2, 960
1:
  sw   zero, 0(t0)
  addi t0, t0, 4
  addi t2, t2, -1
  bnez t2, 1b
  la   t0, user_page             // ... except the user code page (section 10)
  li   t1, 0x80000000
  sub  t0, t0, t1
  srli t0, t0, 10                // its entry: 4 bytes per page
  li   t1, L0ID
  add  t0, t0, t1
  lw   t1, 0(t0)
  ori  t1, t1, U
  sw   t1, 0(t0)
  la   t0, page_d                // ... and page_d is not mapped (section 12)
  li   t1, 0x80000000
  sub  t0, t0, t1
  srli t0, t0, 10
  li   t1, L0ID
  add  t0, t0, t1
  sw   zero, 0(t0)

  SETPTE L1, 0x200, PTE(L0ID, V)                       // 0x80000000: identity, 4 KB pages
  SETPTE L1, 0x201, PTE(L0, V)                         // 0x80400000: the test pages
  SETPTE L1, 0x202, PTE(0x80001000, V | R | W | A | D) // 0x80800000: misaligned megapage
  SETPTE L1, 0x203, PTE(L0, V | A)                     // 0x80c00000: pointer with A set
  SETPTE L1, 0x204, PTE(NOWHERE, V)                    // 0x81000000: level-0 table outside RAM
  SETPTE L1, 0x205, (0x180000 << 10) | V | R | W | A | D   // 0x81400000: megapage at 6 GB (its low
                                                       // 32 bits would be RAM)
  SETPTE L1, 0x206, PTE(0x80000000, V | R | W | A | D) // 0x81800000: megapage onto RAM
  SETPTE L1, 0x207, PTE(L0, V | W)                     // 0x81c00000: W without R at level 1
  SETPTE L1, 0x208, PTE(0x80000000, V | R | W | A | D) // 0x82000000: code alias, no X
  SETPTE L1, 0x209, PTE(0x80000000, V | R | X | A)     // 0x82400000: code alias, executable
  SETPTE L1, 0x20b, PTE(0x80000000, V | R | X)         // 0x82c00000: ... with A = 0
  SETPTE L1, 0x20c, (0x180000 << 10) | V | R | X | A   // 0x83000000: executable, at 6 GB
  SETPTE L0, 0, PTE(D1, V | R | W | A | D)             // supervisor page
  SETPTE L0, 1, PTE(D1, V | R | W | U | A | D)         // user page, same physical page
  SETPTE L0, 2, PTE(D2, V | R | A | D)                 // read-only
  SETPTE L0, 3, PTE(D2, V | X | A | D)                 // execute-only
  SETPTE L0, 4, PTE(D2, V | R | W | A)                 // D = 0
  SETPTE L0, 5, PTE(D2, V | R | W | D)                 // A = 0
  SETPTE L0, 6, PTE(D2, R | W | A | D)                 // V = 0
  SETPTE L0, 7, PTE(D2, V | W | A | D)                 // W without R
  SETPTE L0, 8, PTE(D2, V)                             // a pointer at level 0
  li   t0, L0 + 16 * 4                                 // pages 16-27 for section 6
  li   t1, PTE(CAP, V | R | W | A | D)
  li   t2, 12
1:
  sw   t1, 0(t0)
  addi t0, t0, 4
  addi t1, t1, 0x400
  addi t2, t2, -1
  bnez t2, 1b
  li   t0, D1
  li   t1, 0x11111111
  sw   t1, 0(t0)
  li   t1, 0x11112222
  sw   t1, 4(t0)
  li   t0, D2
  li   t1, 0x22222222
  sw   t1, 0(t0)
  li   t0, CAP                   // page i of section 6 holds 0x1000 + i
  li   t1, 0x1000
  li   t2, 12
1:
  sw   t1, 0(t0)
  li   t3, 0x1000
  add  t0, t0, t3
  addi t1, t1, 1
  addi t2, t2, -1
  bnez t2, 1b

  // paging on; loads and stores as in supervisor mode
  li   t0, (1 << 31) | (L1 >> 12)
  csrw satp, t0
  sfence.vma
  SETMPP MPP_S
  li   t0, MPRV
  csrs mstatus, t0

  // ---- 1. translation ----
  LOAD_OK  1, VA(0), 0x11111111
  LOAD_OK  2, VA(0) + 4, 0x11112222
  LOAD_OK  3, 0x81800000 + (D2 - 0x80000000), 0x22222222   // through the megapage
  LOAD_OK  4, D1, 0x11111111                                // identity map
  STORE_OK 5, VA(0) + 8, 0x5a5a1234
  LOAD_OK  6, D1 + 8, 0x5a5a1234                            // landed in D1

  // ---- 2. user pages ----
  FAULT 7, 13, VA(1), lw, a0, 0(t0)        // supervisor, SUM = 0
  FAULT 8, 15, VA(1), sw, t1, 0(t0)
  li   t0, SUM
  csrs mstatus, t0
  LOAD_OK  9, VA(1), 0x11111111
  STORE_OK 10, VA(1) + 12, 0x0bad0001
  li   t0, SUM
  csrc mstatus, t0
  SETMPP 0                                 // user mode
  LOAD_OK  11, VA(1) + 12, 0x0bad0001
  FAULT 12, 13, VA(0), lw, a0, 0(t0)       // a supervisor page
  FAULT 13, 15, VA(0), sw, t1, 0(t0)
  li   t0, SUM
  csrs mstatus, t0
  FAULT 14, 13, VA(0), lw, a0, 0(t0)       // SUM does not help user mode
  li   t0, SUM
  csrc mstatus, t0
  SETMPP MPP_S

  // ---- 3. permissions ----
  LOAD_OK 15, VA(2), 0x22222222            // read-only
  FAULT 16, 15, VA(2), sw, t1, 0(t0)
  FAULT 17, 13, VA(3), lw, a0, 0(t0)       // execute-only
  FAULT 18, 15, VA(3), sw, t1, 0(t0)
  li   t0, MXR
  csrs mstatus, t0
  LOAD_OK 19, VA(3), 0x22222222            // with MXR
  li   t0, MXR
  csrc mstatus, t0
  LOAD_OK 20, VA(4), 0x22222222            // D = 0: loads work
  FAULT 21, 15, VA(4), sw, t1, 0(t0)       // ... stores fault
  li   t0, MPRV                            // software sets D
  csrc mstatus, t0
  SETPTE L0, 4, PTE(D2, V | R | W | A | D)
  sfence.vma
  li   t0, MPRV
  csrs mstatus, t0
  STORE_OK 22, VA(4) + 4, 0x44440004
  FAULT 23, 13, VA(5), lw, a0, 0(t0)       // A = 0
  FAULT 24, 15, VA(5), sw, t1, 0(t0)
  li   t0, MPRV                            // software sets A
  csrc mstatus, t0
  SETPTE L0, 5, PTE(D2, V | R | W | A | D)
  sfence.vma
  li   t0, MPRV
  csrs mstatus, t0
  LOAD_OK 25, VA(5) + 4, 0x44440004

  // ---- 4. bad entries ----
  FAULT 26, 13, VA(6), lw, a0, 0(t0)       // V = 0
  FAULT 27, 15, VA(6), sw, t1, 0(t0)
  FAULT 28, 13, VA(7), lw, a0, 0(t0)       // W without R
  FAULT 29, 13, VA(8), lw, a0, 0(t0)       // pointer at level 0
  FAULT 61, 13, 0x81c00000, lw, a0, 0(t0)  // W without R at level 1 (not a pointer either)
  FAULT 30, 13, 0x80800000, lw, a0, 0(t0)  // misaligned megapage
  FAULT 31, 15, 0x80800010, sw, t1, 0(t0)
  FAULT 32, 13, 0x80c00000, lw, a0, 0(t0)  // pointer with A set
  FAULT 33, 5, 0x81000000, lw, a0, 0(t0)   // level-0 table outside RAM: access faults
  FAULT 34, 7, 0x81000004, sw, t1, 0(t0)
  FAULT 35, 5, 0x81400000, lw, a0, 0(t0)   // megapage above 4 GB
  FAULT 36, 7, 0x81400008, sw, t1, 0(t0)

  // ---- 5. atomics ----
  FAULT 37, 15, VA(2), amoadd.w, a0, t1, (t0)   // read-only: amo needs W
  FAULT 38, 15, VA(2), sc.w, a0, t1, (t0)       // sc.w too, even without a reservation
  FAULT 39, 13, VA(3), lr.w, a0, (t0)           // execute-only: lr.w needs R
  li   t0, VA(0) + 16
  li   t1, 5
  sw   t1, 0(t0)
  amoadd.w a0, t1, (t0)                         // works on a writable page
  CHECK a0, 5, 40
  lw   a0, 0(t0)
  CHECK a0, 10, 41
  FAULT 42, 4, VA(6) + 2, lw, a0, 0(t0)         // misaligned first, then the page

  // ---- 6. more pages than the TLB holds ----
  li   s2, 2                                    // two passes
2:
  li   t0, VA(16)
  li   t1, 0x1000
  li   t2, 12
1:
  lw   a0, 0(t0)
  li   gp, 43
  bne  a0, t1, fail
  li   t3, 0x1000
  add  t0, t0, t3
  addi t1, t1, 1
  addi t2, t2, -1
  bnez t2, 1b
  addi s2, s2, -1
  bnez s2, 2b
  CHECKR s8, s7, 44

  // ---- 7. a changed entry: sfence.vma, satp ----
  LOAD_OK 45, VA(0), 0x11111111            // in the TLB now
  li   t0, MPRV
  csrc mstatus, t0
  SETPTE L0, 0, PTE(D2, V | R | W | A | D)
  csrr t0, satp
  csrw satp, t0                            // a satp write empties the TLB
  li   t0, MPRV
  csrs mstatus, t0
  LOAD_OK 46, VA(0), 0x22222222
  li   t0, MPRV
  csrc mstatus, t0
  SETPTE L0, 0, PTE(D1, V | R | W | A | D)
  sfence.vma                               // so does sfence.vma
  li   t0, MPRV
  csrs mstatus, t0
  LOAD_OK 47, VA(0), 0x11111111

  // ---- 8. no translation ----
  SETMPP MPP                               // MPP = 11: physical
  LOAD_OK 48, D2, 0x22222222
  SETMPP MPP_S
  csrr s2, satp
  csrw satp, zero                          // paging off: physical
  LOAD_OK 49, D2, 0x22222222
  csrw satp, s2
  li   t0, MPRV
  csrc mstatus, t0

  // ---- 9. supervisor mode with paging ----
  li   t0, MPP
  csrc mstatus, t0
  li   t0, MPP_S
  csrs mstatus, t0
  la   t0, super
  csrw mepc, t0
  mret
super:
  LOAD_OK  50, VA(0), 0x11111111
  STORE_OK 51, VA(0) + 20, 0x5005e555
  LOAD_OK  52, D1 + 20, 0x5005e555         // identity map, from supervisor code
  li   t0, VA(1)                           // a user page
  li   a0, 0x55
t_sfault:
  lw   a0, 0(t0)                           // without SUM: to machine mode, back here
  addi s7, s7, 1
  li   gp, 53
  bne  s8, s7, fail
  CHECK s9, 13, 54
  la   t6, t_sfault
  CHECKR s10, t6, 55
  CHECK a0, 0x55, 56

  // ---- 11. instruction fetches ----
  la   t0, ret_here
  li   t1, 0x80000000
  sub  s2, t0, t1                          // ret_here's offset in the megapage
  li   t0, 0x82400000
  add  t0, t0, s2
  jalr ra, 0(t0)                           // the executable alias: runs, returns
  CHECKR s8, s7, 62
  li   t0, 0x82000000                      // no X
  add  a1, t0, s2
  FETCH_FAULT 63, 12
  la   a1, user_page                       // a user page, from supervisor mode
  FETCH_FAULT 64, 12
  li   a1, 0x82800000                      // nothing mapped
  FETCH_FAULT 65, 12
  li   t0, 0x82c00000                      // A = 0
  add  a1, t0, s2
  FETCH_FAULT 66, 12
  li   t0, 0x83000000                      // above 4 GB
  add  a1, t0, s2
  FETCH_FAULT 67, 1
  li   a0, 0                               // service 4: machine mode takes X away from the alias
  li   a7, 4
  ecall
  addi s7, s7, 1
  sfence.vma
  li   t0, 0x82400000
  add  a1, t0, s2
  FETCH_FAULT 68, 12

  // ---- 12. page boundaries ----
  sfence.vma                               // both TLBs empty
  li   t0, D1
  lw   a0, 0(t0)                           // the data TLB holds D1's page again
  la   t2, cross_load
  jalr ra, 0(t2)                           // to the end of page_a and on into page_b
  CHECK a0, 0x11111111, 70                 // the load near page_a's end
  CHECK a3, 0x123, 71                      // page_b ran
  sfence.vma
  la   t2, cross_jump
  jalr ra, 0(t2)                           // a jump in page_c's last word; page_d is not mapped
  CHECK a3, 0x567, 72
  CHECKR s8, s7, 73

  la   a0, machine
  li   a7, 3
  ecall
  j    fail
machine:
  addi s7, s7, 1

  // ---- 10. user mode ----
  li   t0, MPP
  csrc mstatus, t0                         // MPP = user
  la   t0, user_page
  csrw mepc, t0
  mret

done:
  addi s7, s7, 1
  CHECKR s8, s7, 60
  csrw satp, zero
  j    pass

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  addi s8, s8, 1
  li   tp, 12                    // a fetch fault: back to ra
  beq  s9, tp, 2f
  li   tp, 1
  beq  s9, tp, 2f
  li   tp, 4                     // service 4: L1[0x209] loses X (section 11)
  bne  a7, tp, 3f
  li   tp, L1 + 0x209 * 4
  li   a0, PTE(0x80000000, V | R | A)
  sw   a0, 0(tp)
  li   a7, 0
  j    1f
3:
  li   tp, 3
  bne  a7, tp, 1f
  li   tp, 8                     // an ecall from user or supervisor mode
  bltu s9, tp, 1f
  li   tp, 9
  bgtu s9, tp, 1f
  csrw mepc, a0                  // continue in machine mode at a0
  li   tp, MPP
  csrs mstatus, tp
  li   a7, 0
  mret
1:
  addi tp, s10, 4
  csrw mepc, tp
  mret
2:
  csrw mepc, ra
  mret

ret_here:                        // run through the alias at 0x82400000 (section 11)
  ret

// Section 12: code at page boundaries
  .balign 4096
page_a:
  .skip 4096 - 16
cross_load:                      // page_a + 4080
  li   a0, 0
  li   a3, 0                     // in execute when page_b's fetch misses: no memory access
  lw   a0, 0(t0)                 // reaches execute while the walker reads page_b's entries
  nop                            // page_a's last word
page_b:                          // its entry is walked while the load waits
  li   a3, 0x123
  ret
  .balign 4096
page_c:
jump_back:
  ret
  .skip 4096 - 12
cross_jump:                      // page_c + 4088
  li   a3, 0x567
  j    jump_back                 // page_c's last word
page_d:                          // not mapped: fetch must never take an instruction from here
  .skip 4096

// user code, alone on a user page (the identity map marks this page U)
  .balign 4096
user_page:
  li   t0, VA(1)
  lw   a0, 0(t0)                 // a user page
  li   gp, 57
  li   t6, 0x11111111
  bne  a0, t6, user_fail
  li   t0, VA(0)
  li   a0, 0x55
t_ufault:
  lw   a0, 0(t0)                 // a supervisor page: to machine mode, back here
  addi s7, s7, 1
  li   gp, 58
  bne  s8, s7, user_fail
  li   t6, 13
  bne  s9, t6, user_fail
  li   gp, 59
  li   t6, 0x55
  bne  a0, t6, user_fail
  la   a1, handler               // a supervisor page: fetch fault, back here
  jalr ra, 0(a1)
  addi s7, s7, 1
  li   gp, 69
  bne  s8, s7, user_fail
  li   t6, 12
  bne  s9, t6, user_fail
  bne  s11, a1, user_fail
  la   a0, done
  li   a7, 3
  ecall
user_fail:
  la   a0, fail                  // report gp from machine mode
  li   a7, 3
  ecall
