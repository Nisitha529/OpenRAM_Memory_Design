// harness.v - the SoC for sim/harness/main.cpp, the dedicated Verilator program (simulation step 5):
// faster than tb_soc, with the memory and the console in C++.
//
// The SoC starts in its boot ROM (RESET_PC 0x1000), which jumps to 0x8000_0000. The C++ side
// models the off-chip memory behind the L2 (mem_*), drives the UART's rx pin, and watches:
//   uart_pop / uart_byte   a character the UART starts to send (not in loopback mode)
//   uart_div               the UART's divisor, so typed characters go in at its rate
//   uart_listen            the receive interrupt is on (IER bit 0) and the receive FIFO is
//                          empty: the next typed character can go in
//   store / store_addr / store_data   a store the core commits now (for tohost; the physical address)
//   dbg_pc / dbg_priv      the core's fetch PC (virtual) and its mode, for --sample
//   dbg_trap ...           a trap taken now: cause, interrupt, epc, tval, for --traps
module harness (
  input          clk,
  input          rst,
  output         mem_csb,
  output         mem_web,
  output [20:0]  mem_addr,
  output [255:0] mem_din,
  input  [255:0] mem_dout,
  input          mem_stall,
  input          uart_rx,
  output         uart_tx,
  output         uart_pop,
  output [7:0]   uart_byte,
  output [15:0]  uart_div,
  output         uart_listen,
  output         store,
  output [31:0]  store_addr,
  output [31:0]  store_data,
  output [31:0]  dbg_pc,
  output [1:0]   dbg_priv,
  output         dbg_trap,
  output [3:0]   dbg_cause,
  output         dbg_int,
  output [31:0]  dbg_epc,
  output [31:0]  dbg_tval,
  output         dbg_frozen,   // the pipeline waits for a cache (for the statistics)
  output         dbg_retire    // an instruction finishes now
);
  wire l1d_busy, l2_busy;
  riscv_soc soc (
    .clk(clk), .rst(rst),
    .l1d_flush(1'b0), .l2_flush(1'b0), .l1d_busy(l1d_busy), .l2_busy(l2_busy),
    .mem_csb(mem_csb), .mem_web(mem_web), .mem_addr(mem_addr),
    .mem_din(mem_din), .mem_dout(mem_dout), .mem_stall(mem_stall),
    .uart_tx(uart_tx), .uart_rx(uart_rx)
  );
  assign uart_pop   = soc.u_dev.u_uart.tx_pop_ok & ~soc.u_dev.u_uart.loop;
  assign uart_byte  = soc.u_dev.u_uart.tx_pop_data;
  assign uart_div   = {soc.u_dev.u_uart.dlm, soc.u_dev.u_uart.dll};
  assign uart_listen = soc.u_dev.u_uart.ier[0] & (soc.u_dev.u_uart.rx_cnt == 5'd0) & ~soc.u_dev.u_uart.rx_busy;
  assign store      = soc.memwritem & ~soc.freeze;
  assign store_addr = soc.core.pa_m;
  assign dbg_pc     = soc.core.v_pcf;
  assign dbg_priv   = soc.core.priv;
  assign dbg_trap   = soc.core.trap_now;
  assign dbg_cause  = soc.core.causem;
  assign dbg_int    = soc.core.intm;
  assign dbg_epc    = soc.core.datapath_01.pcplus4m - 32'd4;
  assign dbg_tval   = soc.core.datapath_01.xdatam;
  assign dbg_frozen = soc.freeze;
  assign dbg_retire = soc.core.retire;
  assign store_data = soc.writedatam;
  wire unused = &{1'b0, l1d_busy, l2_busy};
endmodule
