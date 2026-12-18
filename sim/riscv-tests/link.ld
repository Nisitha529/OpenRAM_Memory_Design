/* Memory map of today's SoC for the official tests: 256 KB at address 0, and
   tohost where the testbench watches for the result (as in sw/link.ld). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x00000;
  .text : { *(.text.init) *(.text*) }
  . = ALIGN(0x1000);
  .data : { *(.data*) *(.rodata*) *(.sdata*) }
  .bss  : { *(.bss*) *(.sbss*) }
  .tohost 0x3ff00 (NOLOAD) : { *(.tohost) }
}
