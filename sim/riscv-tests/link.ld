/* Memory map of the SoC for the official tests: RAM at 0x8000_0000, where the tests and
   QEMU expect it, and tohost where the testbench watches for the result (as in sw/link.ld). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  . = ALIGN(0x1000);
  .data : { *(.data*) *(.rodata*) *(.sdata*) }
  .bss  : { *(.bss*) *(.sbss*) }
  .tohost 0x8003ff00 (NOLOAD) : { *(.tohost) }
}
