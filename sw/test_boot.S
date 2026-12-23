// test_boot.S - the boot ROM (SOC-4) and the device tree (SOC-5). sim/run.sh params runs it on
// a core that starts in the boot ROM (RESET_PC = 0x1000), as the SoC does; the ROM must arrive
// here, at the start of RAM, with
//   a0 = the hart ID (0) and a1 = the device tree (0x1040, inside the ROM),
// and the device tree must be a flattened tree (magic, version 17, its size) that names the
// UART ("ns16550a") and the memory ("memory@80000000"). Also: the five instructions of the ROM
// were counted by instret, and a store to the ROM changes nothing.
#include "common.h"

  .section .text.init
  .globl _start
_start:
  mv   s0, a0                    // what the ROM handed over
  mv   s1, a1
  csrr s2, instret               // 5 in the ROM + the 2 above
  CHECK s0, 0, 1
  CHECK s1, 0x1040, 2
  CHECK s2, 7, 3

  // the flattened tree's header is big-endian: lw reads its bytes the other way round
  lw   a0, 0(s1)
  CHECK a0, 0xedfe0dd0, 4        // magic d00dfeed
  lw   a0, 20(s1)
  CHECK a0, 0x11000000, 5        // version 17
  lbu  t0, 4(s1)                 // totalsize, byte by byte
  lbu  t1, 5(s1)
  lbu  t2, 6(s1)
  lbu  t3, 7(s1)
  slli t0, t0, 24
  slli t1, t1, 16
  slli t2, t2, 8
  or   s3, t0, t1
  or   s3, s3, t2
  or   s3, s3, t3                // s3 = the tree's size
  li   gp, 6
  li   t0, 1000
  bltu s3, t0, fail              // a sensible size: 1000 to 4032 bytes (the ROM is 4 KB)
  li   t0, 4033
  bgeu s3, t0, fail

  la   a0, s_uart
  call find
  CHECK a0, 1, 7                 // the UART is named
  la   a0, s_mem
  call find
  CHECK a0, 1, 8                 // and the memory

  // the ROM cannot be changed
  li   t0, 0x1040
  li   t1, 0x12345678
  sw   t1, 0(t0)
  lw   a0, 0(t0)
  CHECK a0, 0xedfe0dd0, 9
  j    pass

// a0 = 1 if the zero-terminated string at a0 appears in the tree (s1, s3 bytes), else 0
find:
  mv   t4, s1                    // where we look
  add  t5, s1, s3                // the end of the tree
1:
  bgeu t4, t5, 4f
  mv   t0, t4
  mv   t1, a0
2:
  lbu  t2, 0(t1)
  beqz t2, 3f                    // the whole string matched
  lbu  t3, 0(t0)
  bne  t2, t3, 5f
  addi t0, t0, 1
  addi t1, t1, 1
  j    2b
3:
  li   a0, 1
  ret
5:
  addi t4, t4, 1
  j    1b
4:
  li   a0, 0
  ret

  TEST_END

  .data
s_uart:
  .string "ns16550a"
s_mem:
  .string "memory@80000000"
