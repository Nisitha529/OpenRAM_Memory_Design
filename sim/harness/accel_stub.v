// accel_stub.v - an empty matmul_accel for the harness (sim/run.sh harness): the same ports,
// its registers read 0 and it never uses memory. The real accelerator's 64 multipliers would
// be evaluated in every cycle; Linux does not need them until milestone 8 (ACCEL=1 builds the
// harness with the real one).
module matmul_accel #(
  parameter N = 8, parameter MAX_DIM = 16, parameter DATA_WIDTH = 16, parameter ACC_WIDTH = 40,
  parameter LINE_ADDR_W = 14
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
  output                       m_csb,
  output                       m_web,
  output     [LINE_ADDR_W-1:0] m_addr,
  output     [127:0]           m_din,
  input      [127:0]           m_dout,
  input                        m_stall
);
  assign rdata  = 32'd0;
  assign busy   = 1'b0;
  assign done   = 1'b0;
  assign m_csb  = 1'b1;
  assign m_web  = 1'b1;
  assign m_addr = {LINE_ADDR_W{1'b0}};
  assign m_din  = 128'd0;
  wire unused = &{1'b0, clk, rst_n, sel, we, addr, wdata, m_dout, m_stall};
endmodule
