// test_devices.S - the UART and the PLIC (milestone 3: SOC-2, SOC-3), and what the address
// map says about devices. Spike has no UART or PLIC here, so it is not compared with Spike.
//
//   1  UART registers after reset; the divisor and the line format; the scratch register;
//      the rest of the UART's window reads 0; an unused PLIC register reads 0
//   2  printing "UART ok" through THR, waiting for LSR.THRE (the testbench prints it)
//   3  UART loopback: characters written to THR come back in RBR, in order. Every read
//      takes exactly one character, so the SoC reads a device exactly once
//   4  PLIC registers: widths of priority, enable and threshold
//   5  receiving by interrupt: loopback characters with the UART's receive interrupt on,
//      through the PLIC (source 1, context 0) as a machine external interrupt (mcause
//      0x8000000b). The handler claims, takes every character, completes. All arrive in order
//   6  masking: priority not above the threshold, or priority 0: no interrupt, claim gives 0
//      and changes nothing; mip.MEIP follows the PLIC; afterwards the source is claimed
//   6b the supervisor context (1): the same source, enabled only there, raises SEIP (mip bit 9,
//      also in sip when delegated) and not MEIP; claim and complete through context 1
//   7  the transmit-empty interrupt: once when enabled, again when the FIFO empties
//   8  atomics on devices fault (lr.w cause 5, sc.w and amo*.w cause 7) and change nothing
//   9  instructions cannot come from a device: a jump to the UART traps with cause 1
//
// The handler counts exceptions in s8 (mcause s9, mepc s10, mtval s11) and returns behind
// the instruction, or to ra for an instruction fetch fault. Interrupts: it counts them in
// s2, claims, reads IIR until nothing is pending (receive: every character goes to the
// buffer at s4, counted in s5; transmit empty: counted in s1), and completes. tp, t3, t4,
// t5 are its own.
#include "common.h"

#define BUF        (RAM_BASE + 0x20000)
#define UART       0x10000000
#define RBR 0
#define THR 0
#define IER 4
#define IIR 8
#define FCR 8
#define LCR 12
#define MCR 16
#define LSR 20
#define MSR 24
#define SCR 28
#define PLIC       0x0c000000
#define PLIC_PRIO1 (PLIC + 4)
#define PLIC_PEND  (PLIC + 0x1000)
#define PLIC_EN0   (PLIC + 0x2000)
#define PLIC_THR0  (PLIC + 0x200000)
#define PLIC_CLM0  (PLIC + 0x200004)
#define PLIC_EN1   (PLIC + 0x2080)       // context 1: supervisor mode
#define PLIC_THR1  (PLIC + 0x201000)
#define PLIC_CLM1  (PLIC + 0x201004)
#define MTIMECMP   0x02004000

// a device register (word) must read this value
.macro CHECK_DEV addr, val, num
  li   t0, \addr
  lw   a0, 0(t0)
  CHECK a0, \val, \num
.endm

// wait (with a time limit) until register r reaches value v
.macro WAIT_FOR r, v, num
  li   gp, \num
  li   t0, 20000
7001:
  li   t6, \v
  beq  \r, t6, 7002f
  addi t0, t0, -1
  bnez t0, 7001b
  j    fail
7002:
.endm

  .section .text.init
  .globl _start
_start:
  li   s1, 0
  li   s2, 0
  li   s3, BUF
  mv   s4, s3
  li   s5, 0
  li   s7, 0
  li   s8, 0
  la   t0, handler
  csrw mtvec, t0
  li   s6, UART

  // ---- 1. UART registers after reset ----
  CHECK_DEV UART + IIR, 0x01, 1      // nothing pending, FIFOs off
  CHECK_DEV UART + LSR, 0x60, 2      // transmitter empty and idle
  CHECK_DEV UART + MSR, 0xb0, 3
  CHECK_DEV UART + LCR, 0x00, 4
  li   t0, 0x83
  sw   t0, LCR(s6)                   // DLAB = 1, 8 data bits
  CHECK_DEV UART + RBR, 0x01, 5      // the divisor starts at 1
  li   t0, 1
  sw   t0, RBR(s6)                   // DLL = 1: 16 cycles per bit
  sw   zero, IER(s6)                 // DLM = 0
  li   t0, 0x03
  sw   t0, LCR(s6)                   // 8N1, DLAB = 0
  li   t0, 0x5a
  sw   t0, SCR(s6)
  CHECK_DEV UART + SCR, 0x5a, 6
  CHECK_DEV UART + 0x3c, 0, 7        // past the eight registers: 0 (not SCR's 0x5a again)
  CHECK_DEV 0x0ffffffc, 0, 8         // inside the PLIC's window, no register: 0
  li   t0, 0x07
  sw   t0, FCR(s6)                   // FIFOs on, both empty
  CHECK_DEV UART + IIR, 0xc1, 9

  // ---- 2. printing ----
  la   a0, hello
  call puts

  // ---- 3. loopback: every read takes exactly one character ----
1:
  lw   t0, LSR(s6)                   // wait until the last character has left the shifter:
  andi t0, t0, 0x40                  // switched to loopback halfway, its bits would reach
  beqz t0, 1b                        // the receiver
  li   t0, 0x10
  sw   t0, MCR(s6)
  li   t0, 0x07
  sw   t0, FCR(s6)                   // both FIFOs empty
  li   t0, 'a'
  sw   t0, THR(s6)
  li   t0, 'b'
  sw   t0, THR(s6)
  li   t0, 'c'
  sw   t0, THR(s6)
  li   a1, 'a'
  li   a2, 'd'
1:
  li   gp, 10
  li   t1, 5000                      // time limit
2:
  lw   t0, LSR(s6)
  andi t0, t0, 1
  bnez t0, 3f
  addi t1, t1, -1
  bnez t1, 2b
  j    fail
3:
  lw   a0, RBR(s6)
  li   gp, 11
  bne  a0, a1, fail
  addi a1, a1, 1
  bne  a1, a2, 1b
  CHECK_DEV UART + LSR, 0x60, 12     // nothing left: no read was repeated or lost

  // ---- 4. PLIC registers ----
  li   t1, -1
  li   t0, PLIC_PRIO1
  sw   t1, 0(t0)
  CHECK_DEV PLIC_PRIO1, 7, 13        // 3-bit priorities
  li   t0, PLIC_EN0
  sw   t1, 0(t0)
  CHECK_DEV PLIC_EN0, 0x6, 14        // sources 1 and 2
  li   t0, PLIC_THR0
  sw   t1, 0(t0)
  CHECK_DEV PLIC_THR0, 7, 15
  sw   zero, 0(t0)                   // threshold 0
  CHECK_DEV PLIC_CLM0, 0, 16         // nothing pending
  li   t0, PLIC_PRIO1
  li   t1, 1
  sw   t1, 0(t0)                     // source 1 (UART): priority 1
  li   t0, PLIC_EN0
  li   t1, 2
  sw   t1, 0(t0)                     // context 0: source 1 only

  // ---- 5. receiving by interrupt ----
  li   t0, 1
  sw   t0, IER(s6)                   // UART: interrupt on received data
  li   t0, 0x800
  csrw mie, t0                       // MEIE
  csrsi mstatus, 8
  li   t0, 'X'
  sw   t0, THR(s6)
  li   t0, 'Y'
  sw   t0, THR(s6)
  li   t0, 'Z'
  sw   t0, THR(s6)
  WAIT_FOR s5, 3, 17
  csrci mstatus, 8
  li   gp, 18
  beqz s2, fail                      // it came by interrupt
  CHECK s9, 0x8000000b, 19           // machine external interrupt
  lbu  a0, 0(s3)
  CHECK a0, 'X', 20
  lbu  a0, 1(s3)
  CHECK a0, 'Y', 21
  lbu  a0, 2(s3)
  CHECK a0, 'Z', 22
  CHECKR s8, s7, 23                  // and no exception

  // ---- 6. masking ----
  mv   s5, zero
  li   s2, 0
  li   t0, PLIC_THR0
  li   t1, 1
  sw   t1, 0(t0)                     // threshold 1: priority 1 is not above it
  li   t0, 'm'
  sw   t0, THR(s6)                   // arrives in the loopback, the UART asks for an interrupt
  li   gp, 24
  li   t1, 2000
1:
  lw   t0, LSR(s6)
  andi t0, t0, 1
  bnez t0, 2f
  addi t1, t1, -1
  bnez t1, 1b
  j    fail
2:
  CHECK_DEV PLIC_PEND, 0x2, 25       // source 1 is pending
  CHECK_DEV PLIC_CLM0, 0, 26         // but not above the threshold: claim gives 0 ...
  CHECK_DEV PLIC_PEND, 0x2, 27       // ... and leaves it pending
  csrr a0, mip
  li   t0, 0x800
  and  a0, a0, t0
  CHECK a0, 0, 28                    // no MEIP
  li   t0, PLIC_THR0
  sw   zero, 0(t0)
  li   t0, PLIC_PRIO1
  sw   zero, 0(t0)                   // priority 0: never
  nop
  csrr a0, mip
  li   t0, 0x800
  and  a0, a0, t0
  CHECK a0, 0, 29
  li   t0, PLIC_PRIO1
  li   t1, 1
  sw   t1, 0(t0)
  nop
  nop
  csrr a0, mip
  li   t0, 0x800
  and  a0, a0, t0
  CHECK a0, 0x800, 30                // MEIP: the PLIC interrupts context 0
  CHECKR s2, zero, 31                // MIE is off: nothing was taken
  CHECK_DEV PLIC_CLM0, 1, 32         // claim by hand
  CHECK_DEV PLIC_PEND, 0, 33         // claimed: not pending
  CHECK_DEV UART + RBR, 'm', 34
  li   t0, PLIC_CLM0
  li   t1, 1
  sw   t1, 0(t0)                     // complete
  nop
  nop
  csrr a0, mip
  li   t0, 0x800
  and  a0, a0, t0
  CHECK a0, 0, 35                    // the character is taken: nothing more

  // ---- 6b. the supervisor context ----
  li   t0, PLIC_EN0
  sw   zero, 0(t0)                   // context 0: nothing
  li   t0, PLIC_THR1
  sw   zero, 0(t0)
  li   t0, PLIC_EN1
  li   t1, 2
  sw   t1, 0(t0)                     // context 1: source 1
  li   t0, 's'
  sw   t0, THR(s6)                   // the loopback brings it back: the UART asks again
  li   gp, 51
  li   t1, 2000
1:
  csrr a0, mip
  li   t0, 0x200
  and  t0, a0, t0
  bnez t0, 2f                        // SEIP
  addi t1, t1, -1
  bnez t1, 1b
  j    fail
2:
  li   t0, 0x800
  and  a0, a0, t0
  CHECK a0, 0, 52                    // not MEIP
  li   t0, 0x200
  csrw mideleg, t0
  csrr a0, sip
  CHECK a0, 0x200, 53                // delegated: supervisor mode sees it
  csrw mideleg, zero
  li   t0, 2
  csrc mip, t0                       // a read-modify-write of mip while the PLIC asserts SEIP:
                                     // it must not copy that into mip's own SEIP bit (check 58)
  CHECKR s2, zero, 54                // nothing was taken (machine mode, SEIE = 0)
  CHECK_DEV PLIC_CLM0, 0, 55         // not for context 0
  CHECK_DEV PLIC_CLM1, 1, 56         // context 1 claims it
  CHECK_DEV UART + RBR, 's', 57
  li   t0, PLIC_CLM1
  li   t1, 1
  sw   t1, 0(t0)                     // complete
  nop
  nop
  csrr a0, mip
  li   t0, 0x200
  and  a0, a0, t0
  CHECK a0, 0, 58                    // nothing more
  li   t0, PLIC_EN1
  sw   zero, 0(t0)
  li   t0, PLIC_EN0
  li   t1, 2
  sw   t1, 0(t0)                     // context 0: source 1 again

  // ---- 7. the transmit-empty interrupt ----
  mv   s1, zero
  sw   zero, MCR(s6)                 // loopback off: characters go out on tx again
  li   t0, 2
  sw   t0, IER(s6)                   // transmit empty, while the FIFO is empty
  csrsi mstatus, 8
  WAIT_FOR s1, 1, 36
  li   t0, '!'
  sw   t0, THR(s6)                   // once the shifter takes it, the FIFO is empty again
  WAIT_FOR s1, 2, 37
  csrci mstatus, 8
  sw   zero, IER(s6)
  li   t0, '\n'                      // end the testbench's console line ("!")
  sw   t0, THR(s6)
  CHECKR s8, s7, 38

  // ---- 8. atomics on devices ----
  li   t0, MTIMECMP
  li   t1, 0x1234
  sw   t1, 0(t0)
  li   a0, 0x55
t_lr:
  lr.w a0, (t0)
  addi s7, s7, 1
  CHECK s9, 5, 39                    // lr.w: load access fault
  CHECKR s8, s7, 39
  CHECK a0, 0x55, 40
t_amo:
  amoadd.w a0, t1, (t0)
  addi s7, s7, 1
  CHECK s9, 7, 41                    // amo*.w: store access fault
  li   t6, MTIMECMP
  CHECKR s11, t6, 42                 // mtval: the address
  CHECK a0, 0x55, 43
t_sc:
  sc.w a0, t1, (t0)
  addi s7, s7, 1
  CHECK s9, 7, 44
  CHECKR s8, s7, 45
  CHECK_DEV MTIMECMP, 0x1234, 46     // unchanged

  // ---- 9. no instructions from a device ----
  li   t0, UART
t_jump:
  jalr ra, 0(t0)
  addi s7, s7, 1
  CHECKR s8, s7, 47
  CHECK s9, 1, 48
  li   t6, UART
  CHECKR s10, t6, 49
  CHECKR s11, t6, 50

  // these depend on when the interrupts came
  li   s1, 0
  li   s2, 0
  li   tp, 0
  li   t3, 0
  li   t4, 0
  li   t5, 0
  j    pass

// print the string at a0, waiting for an empty transmit FIFO before each character
puts:
  li   t1, UART
1:
  lbu  t2, 0(a0)
  beqz t2, 3f
2:
  lw   t0, LSR(t1)
  andi t0, t0, 0x20
  beqz t0, 2b
  sw   t2, THR(t1)
  addi a0, a0, 1
  j    1b
3:
  ret

  TEST_END

  .balign 4
handler:
  csrr s9, mcause
  csrr s10, mepc
  csrr s11, mtval
  bltz s9, 3f
  addi s8, s8, 1                     // an exception
  li   tp, 1
  bne  s9, tp, 1f
  csrw mepc, ra                      // instruction fetch: back to where the jump came from
  mret
1:
  addi tp, s10, 4
  csrw mepc, tp
  mret
3:
  addi s2, s2, 1                     // an interrupt: from the PLIC
  li   tp, PLIC_CLM0
  lw   t5, 0(tp)                     // claim
  li   tp, UART
4:
  lw   t4, IIR(tp)
  andi t4, t4, 0xf
  li   t3, 1
  beq  t4, t3, 6f                    // nothing (more) pending
  li   t3, 2
  beq  t4, t3, 5f                    // transmit empty: reading IIR cleared it
7:
  lw   t3, LSR(tp)                   // received data: take every character
  andi t3, t3, 1
  beqz t3, 4b
  lw   t3, RBR(tp)
  sb   t3, 0(s4)
  addi s4, s4, 1
  addi s5, s5, 1
  j    7b
5:
  addi s1, s1, 1
  j    4b
6:
  li   tp, PLIC_CLM0
  sw   t5, 0(tp)                     // complete
  mret

  .data
hello:
  .string "UART ok\n"
