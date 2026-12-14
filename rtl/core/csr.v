// Read-only CSRs: cycle and instret counters, and the core ID (mhartid).
//
// A CSR instruction reads in the execute stage. The controller makes the ALU
// compute 0 + srcb with srcb = rdata (alusrca = 1, alusrcb = 11), so the value
// takes the ordinary ALU result path and is forwarded like any ALU result.
//
//   address   name               value
//   0xC00     cycle,   0xB00 mcycle      clock cycles since reset, low word
//   0xC80     cycleh,  0xB80 mcycleh     high word
//   0xC02     instret, 0xB02 minstret    instructions retired, low word
//   0xC82     instreth,0xB82 minstreth   high word
//   0xF14     mhartid                    HART_ID (parameter)
//   others                               0
//
// cycle counts every clock, frozen or not. instret counts an instruction when it
// leaves writeback (retire = a valid instruction in writeback and no freeze).
// Bubbles (from taken branches, load-use stalls and divides) are not valid, so
// they are not counted. The two instructions just ahead of a reading
// instruction (in memory and writeback) are not yet counted; the difference of
// two reads therefore counts the first reading instruction and everything
// between them.
//
// All of these are read-only. The core has no traps, so a CSR instruction that
// would write one (csrrw, or csrrs / csrrc with rs1 != x0) still returns the
// value and the write is ignored.
module csr #(
  parameter HART_ID = 0
) (
  input             clk,
  input             reset,
  input      [11:0] addr,      // CSR address (the I-type immediate)
  input             retire,    // an instruction leaves writeback this cycle
  output reg [31:0] rdata
);

  reg [63:0] cycle_q;
  reg [63:0] instret_q;

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      cycle_q   <= 64'd0;
      instret_q <= 64'd0;
    end else begin
      cycle_q <= cycle_q + 64'd1;
      if (retire)
        instret_q <= instret_q + 64'd1;
    end
  end

  always @(*) begin
    case (addr)
      12'hC00, 12'hB00: rdata = cycle_q[31:0];
      12'hC80, 12'hB80: rdata = cycle_q[63:32];
      12'hC02, 12'hB02: rdata = instret_q[31:0];
      12'hC82, 12'hB82: rdata = instret_q[63:32];
      12'hF14:          rdata = HART_ID;
      default:          rdata = 32'd0;
    endcase
  end

endmodule
