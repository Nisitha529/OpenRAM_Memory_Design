/* As link.ld, for the virtual-memory start-up code (env/v): it also needs _end, the end of
   its data, above which it puts its stacks, and the test's code must not share page 0
   with the start-up code. Its demand-paging pool lies at 0x8004_0000 -
   0x8007_ffff, above tohost, so these tests need a testbench with 512 KB (MEM_BITS = 19). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text.init : { *(.text.init) }
  . = ALIGN(0x1000);                    /* the test's code from user page 1 on: env/v never maps page 0 */
  .text : { *(.text*) }
  . = ALIGN(0x1000);
  .data : { *(.data*) *(.rodata*) *(.sdata*) }
  .bss  : { *(.bss*) *(.sbss*) }
  _end = .;
  .tohost 0x8003ff00 (NOLOAD) : { *(.tohost) }
}
