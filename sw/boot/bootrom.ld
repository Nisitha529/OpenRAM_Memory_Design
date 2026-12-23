OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x1000;
  .text : { *(.text) }
  ASSERT(. <= 0x2000, "the boot ROM is 4 KB")
}
