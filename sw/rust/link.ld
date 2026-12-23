/* Memory map of the Rust program (RAM: 0x8000_0000 - 0x83FF_FFFF, 64 MB)
 *   0x8000_0000  code, read-only data, data, bss (loaded into RAM by the testbench)
 *   0x8002_0000  top of the stack (it grows down)
 *   0x8003_ff00  tohost: the testbench watches it (sw/link.ld)
 *   0x8004_0000  the RAM test starts here and goes to the end of RAM
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.init) *(.text .text.*) }
  .rodata : ALIGN(4) { *(.srodata .srodata.*) *(.rodata .rodata.*) }
  .data : ALIGN(4) { *(.sdata .sdata.*) *(.data .data.*) }
  .bss (NOLOAD) : ALIGN(4) {
    _bss_start = .;
    *(.sbss .sbss.*) *(.bss .bss.*) *(COMMON)
    . = ALIGN(4);
    _bss_end = .;
  }
  ASSERT(. <= 0x80018000, "program too large: it would run into the stack")
  _stack_top = 0x80020000;
  _ram_test_start = 0x80040000;
  _ram_end = 0x84000000;
  tohost = 0x8003ff00;
  /DISCARD/ : { *(.eh_frame) *(.eh_frame_hdr) }
}
