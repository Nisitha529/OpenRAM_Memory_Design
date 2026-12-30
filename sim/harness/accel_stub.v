// accel_stub.v - an empty matmul_accel for the harness (sim/run.sh harness): the same ports,
// its registers read 0 (ID too, so a driver finds no accelerator) and it never uses memory or
// its interrupt. The real accelerator's 64 multipliers are evaluated in every cycle, so runs
// that do not need them are faster with this one (ACCEL=1 builds the harness with the real one).
module matmul_accel #(
  parameter N = 8, parameter MAX_DIM = 16, parameter DATA_WIDTH = 16, parameter ACC_WIDTH = 40,
  parameter LINE_ADDR_W = 28
) (
  input                        clk,
  input                        rst_n,
  input                        sel,
  input                        we,
  input      [12:0]            addr,
  input      [31:0]            wdata,
  output     [31:0]            rdata,
  output                       busy,
  output                       done,
  output                       irq,
  output                       m_csb,
  output                       m_web,
  output     [LINE_ADDR_W-1:0] m_addr,
  output     [127:0]           m_din,
  input      [127:0]           m_dout,
  input                        m_stall,
  input                        m_err
);
  assign rdata  = 32'd0;
  assign busy   = 1'b0;
  assign done   = 1'b0;
  assign irq    = 1'b0;
  assign m_csb  = 1'b1;
  assign m_web  = 1'b1;
  assign m_addr = {LINE_ADDR_W{1'b0}};
  assign m_din  = 128'd0;
  wire unused = &{1'b0, clk, rst_n, sel, we, addr, wdata, m_dout, m_stall, m_err};
endmodule
