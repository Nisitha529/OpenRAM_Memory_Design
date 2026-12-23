// addr_map.v - the SoC's address map, in one place (riscv_soc.v and the testbench use it).
// The standard devices sit where QEMU's virt board has them, so the same software runs on
// both (requirements, appendix B):
//
//   0x0000_1000 - 0x0000_1FFF  boot ROM: the reset address, and the device tree (bootrom.v)
//   0x0200_0000 - 0x0200_FFFF  CLINT: timer and software interrupt
//   0x0C00_0000 - 0x0FFF_FFFF  PLIC: interrupt controller
//   0x1000_0000 - 0x1000_00FF  UART (16550)
//   0x4000_0000 - 0x4000_1FFF  matmul_accel: registers and buffers
//   0x4001_0000 - 0x4001_0007  SYSCTRL: L1D maintenance, cycle counter
//   0x8000_0000 - 0x83FF_FFFF  RAM, 64 MB, through the caches
//
// Anything else has nothing behind it: an access there is an access fault (TRAP-7).
// Devices are never cached; instructions come only from RAM and the boot ROM. The ROM
// counts as a device for loads (a store to it changes nothing).
module addr_map (
  input  [31:0] addr,
  output        ram,
  output        rom,
  output        clint,
  output        plic,
  output        uart,
  output        accel,
  output        sysctl,
  output        dev            // one of the devices
);
  assign ram    = (addr[31:26] == 6'b100000);
  assign rom    = (addr[31:12] == 20'h00001);
  assign clint  = (addr[31:16] == 16'h0200);
  assign plic   = (addr[31:26] == 6'b000011);
  assign uart   = (addr[31:8]  == 24'h100000);
  assign accel  = (addr[31:13] == 19'h20000);
  assign sysctl = (addr[31:3]  == 29'h08002000);
  assign dev    = rom | clint | plic | uart | accel | sysctl;
  wire   unused_low = &{1'b0, addr[2:0]};      // byte offset inside a word
endmodule
