// devices.v - the standard devices: CLINT (clint.v), PLIC (plic.v) and UART (uart16550.v),
// at the addresses in addr_map.v. riscv_soc.v uses it, and so does the testbench with
// perfect memories, so both see the same devices.
//
// Bus: req = 1 for an access entering the memory stage at this edge. The SoC makes sure
// it comes exactly once per instruction (MEM-3): an instruction that has entered the
// memory stage always finishes. Reads take effect at that edge (a UART read takes a
// character, a PLIC claim takes an interrupt), and rdata holds the value until the next
// read here. Use lw / sw only: the devices ignore byte masks.
//
// PLIC sources: 1 the UART, 2 the accelerator (accel_irq). Contexts: 0 machine mode
// (meip), 1 supervisor mode (seip). UART registers are 4 bytes apart; the rest of its
// 256-byte window reads 0 and ignores writes.
module devices (
  input             clk,
  input             reset,
  input             req,           // an access to one of these devices, now
  input             we,
  input      [31:0] addr,
  input      [31:0] wdata,
  output reg [31:0] rdata,
  input             accel_irq,
  output            msip,          // to mip: software interrupt (CLINT)
  output            mtip,          // ... timer interrupt (CLINT)
  output            meip,          // ... external interrupt, machine mode (PLIC context 0)
  output            seip,          // ... supervisor mode (PLIC context 1)
  output     [63:0] mtime,         // the CLINT's mtime, for the core's time CSR
  output            uart_tx,
  input             uart_rx
);

  wire a_ram, a_rom, a_clint, a_plic, a_uart, a_accel, a_sys, a_dev;
  addr_map u_map (.addr(addr), .ram(a_ram), .rom(a_rom), .clint(a_clint), .plic(a_plic), .uart(a_uart),
                  .accel(a_accel), .sysctl(a_sys), .dev(a_dev));
  wire unused_map = &{1'b0, a_ram, a_rom, a_accel, a_sys, a_dev};
  wire a_uart_reg = a_uart & (addr[7:5] == 3'd0);

  wire [31:0] clint_rdata, plic_rdata;
  wire [7:0]  uart_rdata;
  wire        uart_irq;

  clint u_clint (
    .clk   (clk),
    .reset (reset),
    .we    (req & we & a_clint),
    .waddr (addr[15:0]),
    .wdata (wdata),
    .raddr (addr[15:0]),
    .rdata (clint_rdata),
    .msip  (msip),
    .mtip  (mtip),
    .mtime_o (mtime)
  );

  plic #(.NSRC(2), .NCTX(2), .PRIO_BITS(3)) u_plic (
    .clk   (clk),
    .reset (reset),
    .we    (req & we & a_plic),
    .re    (req & ~we & a_plic),
    .addr  (addr[25:0]),
    .wdata (wdata),
    .rdata (plic_rdata),
    .src   ({accel_irq, uart_irq}),
    .eip   ({seip, meip})
  );

  uart16550 u_uart (
    .clk   (clk),
    .reset (reset),
    .we    (req & we & a_uart_reg),
    .re    (req & ~we & a_uart_reg),
    .addr  (addr[4:2]),
    .wdata (wdata[7:0]),
    .rdata (uart_rdata),
    .irq   (uart_irq),
    .tx    (uart_tx),
    .rx    (uart_rx)
  );

  always @(posedge clk)
    if (reset)
      rdata <= 32'd0;
    else if (req && !we)
      rdata <= a_clint    ? clint_rdata :
               a_plic     ? plic_rdata  :
               a_uart_reg ? {24'd0, uart_rdata} : 32'd0;

endmodule
