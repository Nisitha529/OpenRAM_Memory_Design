/* Memory map (byte addresses). RAM starts at 0x8000_0000 (64 MB); the test programs use
 * its first 256 KB, which is what the testbench models by default.
 *   0x8000_0000  code (.text)
 *   0x8000_8000  data (.data/.bss)
 *   0x8003_ff00  tohost: the program stores its result here (1 = pass)
 *   0x8003_ff08  fromhost: not used, but Spike only watches tohost if both names exist
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  . = 0x80008000;
  .data : { *(.data*) *(.rodata*) *(.sdata*) }
  .bss  : { *(.bss*) *(.sbss*) }
  tohost = 0x8003ff00;
  fromhost = 0x8003ff08;
}
