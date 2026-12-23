// Trace port (SOC-6): one record for every instruction that finishes or traps, in
// program order. sim/run.sh spike compares the records with the Spike simulator.
//
// The module only watches the core; nothing in the core depends on it. It is built
// only with EN_TRACE = 1 (riscv_module.v), because the records need about 140
// flip-flops that the core itself has no use for.
//
// Instructions commit in the memory stage, but the result of a load or a multiply
// is only known in writeback, so a record appears one stage after its instruction
// commits. valid is high for exactly one cycle per instruction, also when the
// pipeline then freezes. Instructions that were dropped (behind a taken branch, a
// trap, mret or a CSR write) and bubbles give no record.
//
//   valid             the record below is complete
//   pc, insn          the instruction
//   interrupt         the trap is an interrupt, taken before this instruction ran
//   trap              it trapped and had no other effect: cause and tval are what
//                     mcause and mtval receive, pc is what mepc receives
//   rd, rd_data       the register it wrote; rd = 0 if none
//   load, store       it read or wrote memory or a device at addr; amo*.w does both
//   mask, store_data  bytes a store wrote (bit i = byte i), in their byte lanes
// cause and tval mean something only with trap, addr only with load or store, mask
// and store_data only with store.
module trace #(
  parameter DATA_WIDTH = 32
) (
  input                         clk,
  input                         reset,
  input                         freeze,      // CACHE: pipeline held
  // execute
  input      [31:0]             instre,
  // memory stage, the commit point
  input                         commit_m,    // it holds an instruction that commits ...
  input                         trap_m,      // ... or one that traps
  input                         intm,        // ... because of an interrupt
  input      [3:0]              causem,
  input      [DATA_WIDTH-1:0]   tvalm,
  input                         memreadm,
  input                         memwritem,
  input      [DATA_WIDTH-1:0]   writedatam,  // what is written
  input      [DATA_WIDTH/8-1:0] wmaskm,
  // writeback
  input      [DATA_WIDTH-1:0]   pcplus4w,
  input      [DATA_WIDTH-1:0]   aluresultw,
  input                         regwritew,
  input      [4:0]              rdw,
  input      [DATA_WIDTH-1:0]   resultw,
  // the record
  output reg                    valid,
  output     [DATA_WIDTH-1:0]   pc,
  output reg [31:0]             insn,
  output reg                    trap,
  output reg                    interrupt,
  output reg [3:0]              cause,
  output reg [DATA_WIDTH-1:0]   tval,
  output     [4:0]              rd,
  output     [DATA_WIDTH-1:0]   rd_data,
  output reg                    load,
  output reg                    store,
  output     [DATA_WIDTH-1:0]   addr,
  output reg [DATA_WIDTH/8-1:0] mask,
  output reg [DATA_WIDTH-1:0]   store_data
);

  localparam [DATA_WIDTH-1:0] PC_STEP = 4;

  reg [31:0] instrm;

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      valid      <= 1'b0;
      instrm     <= 32'd0;
      insn       <= 32'd0;
      trap       <= 1'b0;
      interrupt  <= 1'b0;
      cause      <= 4'd0;
      tval       <= {DATA_WIDTH{1'b0}};
      load       <= 1'b0;
      store      <= 1'b0;
      mask       <= {(DATA_WIDTH/8){1'b0}};
      store_data <= {DATA_WIDTH{1'b0}};
    end else begin
      // Not held by freeze: writeback keeps its instruction then, but the record
      // has already been given
      valid <= ~freeze & (commit_m | trap_m);
      if (!freeze) begin
        instrm     <= instre;
        insn       <= instrm;
        trap       <= trap_m;
        interrupt  <= trap_m & intm;
        cause      <= causem;
        tval       <= tvalm;
        load       <= memreadm;
        store      <= memwritem;
        mask       <= wmaskm;
        store_data <= writedatam;
      end
    end
  end

  assign pc      = pcplus4w - PC_STEP;
  assign rd      = regwritew ? rdw : 5'd0;
  assign rd_data = resultw;
  assign addr    = aluresultw;

endmodule
