// bootrom.S - the boot ROM at 0x0000_1000, the reset address of the SoC (SOC-4).
// Like QEMU's: a0 = the hart ID, a1 = the device tree (soc.dtb, inside this ROM), then a
// jump to the start of RAM, where the loader has put the software (OpenSBI or a kernel).
// make_bootrom.py turns it into rtl/soc/bootrom.v.
  .section .text
  .globl _start
_start:
  auipc t0, 0                // 0x1000
  csrr  a0, mhartid
  lw    a1, 20(t0)           // the device tree
  lw    t0, 24(t0)           // where to start
  jr    t0
  .word dtb                  // offset 20: the device tree
  .word 0x80000000           // offset 24: the start of RAM
  .balign 64
dtb:
  .incbin "soc.dtb"
