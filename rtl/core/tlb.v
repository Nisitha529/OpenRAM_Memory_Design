// tlb.v - one Sv32 TLB: ENTRIES fully associative entries, filled round robin (mmu.v uses
// one for data and one for instructions). An entry holds a virtual page, the physical page,
// a megapage flag and the leaf's flags D A G U X W R. The lookup is combinational; a fill
// and a flush take effect at the clock edge (a flush wins). Address-space IDs do not exist.
module tlb #(
  parameter ENTRIES = 8
) (
  input             clk,
  input             reset,
  input             flush,
  // lookup
  input      [19:0] vpn,
  output reg        hit,
  output reg [21:0] ppn,
  output reg        mega,
  output reg [7:1]  flags,
  // fill
  input             fill,
  input      [19:0] fill_vpn,
  input      [21:0] fill_ppn,
  input             fill_mega,
  input      [7:1]  fill_flags
);

  localparam IDX = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;
  localparam [31:0] LAST = ENTRIES - 1;

  reg [ENTRIES-1:0] t_v;
  reg [19:0]        t_vpn  [0:ENTRIES-1];
  reg [ENTRIES-1:0] t_mega;
  reg [21:0]        t_ppn  [0:ENTRIES-1];
  reg [7:1]         t_fl   [0:ENTRIES-1];
  reg [IDX-1:0]     next;

  integer i;
  always @(*) begin
    hit = 1'b0; ppn = 22'd0; mega = 1'b0; flags = 7'd0;
    for (i = ENTRIES - 1; i >= 0; i = i - 1)          // the lowest matching entry
      if (t_v[i] && t_vpn[i][19:10] == vpn[19:10] && (t_mega[i] || t_vpn[i][9:0] == vpn[9:0])) begin
        hit = 1'b1; ppn = t_ppn[i]; mega = t_mega[i]; flags = t_fl[i];
      end
  end

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      t_v    <= {ENTRIES{1'b0}};
      t_mega <= {ENTRIES{1'b0}};
      next   <= {IDX{1'b0}};
    end else begin
      if (fill) begin
        t_v[next]    <= 1'b1;
        t_vpn[next]  <= fill_vpn;
        t_mega[next] <= fill_mega;
        t_ppn[next]  <= fill_ppn;
        t_fl[next]   <= fill_flags;
        next         <= (next == LAST[IDX-1:0]) ? {IDX{1'b0}} : next + 1'b1;
      end
      if (flush)
        t_v <= {ENTRIES{1'b0}};
    end
  end

endmodule
