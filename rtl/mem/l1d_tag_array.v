// l1d_tag_array: the L1D's tags, 32 rows x 18 bits (bit 17 valid, bits 16:0 the tag; the L1D is
// write-through, so there is no dirty bit). Always flip-flops, in every build: the L1D needs the
// "drop" port below, which an SRAM macro cannot offer.
//
// Ports 0 and 1 behave as the OpenRAM macro the generated L1D expects (as in ff_ram_1r1w):
//   * a request is presented before a rising clock edge and taken at that edge
//   * port 0 (write) updates the row at that edge
//   * port 1 (read) registers the row number; its data is valid during the following cycle
//
// Drop port (coherent accelerator DMA, docs/accelerator_coherent_dma_proposal.md): at a rising edge
// with inv_csb = 0, the row inv_addr loses its valid bit if it is valid and holds the tag inv_tag.
// The accelerator's DMA has just written that line into the L2, so the L1D's copy is old. A row that
// holds another tag (CPU data that only shares the row) is left alone. If port 0 writes the same row
// at the same edge (the controller installing a line, at the edge that ends the cycle in which it
// answers), the written entry is kept, but without its valid bit when it is the line being dropped.
// So whatever the timing, a dropped line is not valid after that edge. (Under the ownership rule the
// controller never installs the line the DMA writes; this only removes a one-cycle corner.)
//
// The generated L1D (cache/output/l1d/l1d.v) gets the drop port from cache/patch_l1d_invalidate.py.
module l1d_tag_array #(
  parameter ADDR_WIDTH = 5,                       // 32 rows
  parameter TAG_WIDTH  = 17
) (
`ifdef USE_POWER_PINS
  inout                       vccd1,
  inout                       vssd1,
`endif
  // Port 0: write
  input                       clk0,
  input                       csb0,
  input      [ADDR_WIDTH-1:0] addr0,
  input      [TAG_WIDTH:0]    din0,
  // Port 1: read
  input                       clk1,
  input                       csb1,
  input      [ADDR_WIDTH-1:0] addr1,
  output     [TAG_WIDTH:0]    dout1,
  // Drop port (uses clk0)
  input                       inv_csb,
  input      [ADDR_WIDTH-1:0] inv_addr,
  input      [TAG_WIDTH-1:0]  inv_tag
);
  localparam RAM_DEPTH = 1 << ADDR_WIDTH;

  reg [TAG_WIDTH:0]    mem [0:RAM_DEPTH-1];
  reg [ADDR_WIDTH-1:0] addr1_reg;

  wire [TAG_WIDTH:0] inv_row   = mem[inv_addr];
  wire               inv_hit   = !inv_csb && inv_row[TAG_WIDTH] && (inv_row[TAG_WIDTH-1:0] == inv_tag);
  wire               write_it  = !csb0;
  wire               same_row  = write_it && (addr0 == inv_addr);
  wire               write_inv = same_row && !inv_csb && (din0[TAG_WIDTH-1:0] == inv_tag);

  always @(posedge clk0) begin
    if (write_it)
      mem[addr0] <= write_inv ? {1'b0, din0[TAG_WIDTH-1:0]} : din0;
    if (inv_hit && !same_row)
      mem[inv_addr] <= {1'b0, inv_row[TAG_WIDTH-1:0]};
  end

  // Only follow a new address when the port is selected; otherwise keep showing the last row read.
  always @(posedge clk1)
    if (!csb1)
      addr1_reg <= addr1;
  assign dout1 = mem[addr1_reg];

endmodule
