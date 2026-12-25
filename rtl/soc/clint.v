// CLINT: the machine timer and the machine software interrupt, compatible with
// SiFive's CLINT (SOC-1), so OpenSBI and Linux find the registers where they expect.
//
//   offset   register
//   0x0000   msip           bit 0: machine software interrupt
//   0x4000   mtimecmp low   } the timer interrupt is pending while mtime >= mtimecmp
//   0x4004   mtimecmp high  }
//   0xBFF8   mtime low      } counts clock cycles: the device tree's timebase-frequency
//   0xBFFC   mtime high     } is the clock frequency
//
// Only whole words (lw, sw). Other offsets read 0 and ignore writes. A write to mtime
// replaces that cycle's count. mtimecmp starts at its largest value, so no timer
// interrupt is pending after reset. Reads are combinational; the SoC registers them.
// Both interrupt outputs come from flip-flops: the timer interrupt follows a new mtime
// or mtimecmp one cycle late, which the specification allows ("eventually").
module clint (
  input             clk,
  input             reset,
  input             we,        // write wdata at waddr now (one cycle per store)
  input      [15:0] waddr,     // byte offsets
  input      [31:0] wdata,
  input      [15:0] raddr,
  output reg [31:0] rdata,
  output reg        msip,      // machine software interrupt
  output reg        mtip,      // machine timer interrupt
  output     [63:0] mtime_o    // mtime, for the core's time CSR (PRIV-6)
);

  reg [63:0] mtime, mtimecmp;
  assign mtime_o = mtime;

  always @(*) begin
    case (raddr)
      16'h0000: rdata = {31'd0, msip};
      16'h4000: rdata = mtimecmp[31:0];
      16'h4004: rdata = mtimecmp[63:32];
      16'hBFF8: rdata = mtime[31:0];
      16'hBFFC: rdata = mtime[63:32];
      default:  rdata = 32'd0;
    endcase
  end

  always @(posedge clk) begin
    if (reset) begin
      msip     <= 1'b0;
      mtip     <= 1'b0;
      mtime    <= 64'd0;
      mtimecmp <= {64{1'b1}};
    end else begin
      if (we && waddr == 16'hBFF8)      mtime[31:0]  <= wdata;
      else if (we && waddr == 16'hBFFC) mtime[63:32] <= wdata;
      else                              mtime        <= mtime + 64'd1;
      if (we && waddr == 16'h0000) msip <= wdata[0];
      if (we && waddr == 16'h4000) mtimecmp[31:0]  <= wdata;
      if (we && waddr == 16'h4004) mtimecmp[63:32] <= wdata;
      mtip <= (mtime >= mtimecmp);
    end
  end

endmodule
