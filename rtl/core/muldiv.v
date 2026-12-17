// M extension unit: the multiplier and the divider, and their pipeline plumbing.
//
// Multiply (mul, mulh, mulhsu, mulhu) takes two cycles:
//   execute  the forwarded operands and funct3 are registered (only when a
//            multiply is in execute, so the multiplier does not toggle otherwise)
//   memory   the multiplier works on the registered operands for the whole cycle
//            and the result is registered into writeback
//   writeback  the result mux selects mulresultw (resultsrc = 11)
// The controller gives multiplies resultsrc = 11. Bit 0 of that is what the
// hazard unit's load-use check looks at, so an instruction that needs the
// product in the very next cycle waits one cycle, exactly as after a load, and
// then gets it forwarded from writeback.
//
// Divide (div, divu, rem, remu) stays in execute for 33 cycles (divider.v).
// mdstall holds fetch, decode and execute meanwhile and sends bubbles into the
// memory stage, so the instructions ahead of the divide drain normally. The
// result leaves execute on the ALU result path (divresulte), so ordinary
// forwarding from the memory stage delivers it to the next instruction.
//
// cancel drops whatever is in execute (a trap in an older instruction will use it):
// a running divide stops, and a multiply does not move on to the memory stage.
module muldiv (
  input         clk,
  input         reset,
  input         freeze,       // CACHE: whole pipeline held
  input         mule,         // multiply in execute
  input         dive,         // divide in execute
  input         cancel,       // drop the multiply or divide in execute
  input  [2:0]  funct3e,
  input  [31:0] srcae,        // rs1 after forwarding
  input  [31:0] srcbe,        // rs2 after forwarding
  output        mdstall,      // divide busy: hold F/D/E, bubble into M
  output [31:0] divresulte,
  output [31:0] mulresultw
);

  // ---------------- multiply ----------------
  reg  [31:0] mul_a, mul_b;   // operands, memory stage
  reg  [1:0]  mul_f;
  reg         mulm;           // a multiply is in the memory stage
  reg  [31:0] mul_y;          // result, writeback stage
  wire [31:0] product;

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      mul_a <= 32'd0;
      mul_b <= 32'd0;
      mul_f <= 2'd0;
      mulm  <= 1'b0;
      mul_y <= 32'd0;
    end else if (!freeze) begin
      // mdstall cannot be high with a multiply in execute (a divide is there),
      // but the memory stage then gets a bubble, so mulm must not stay set
      mulm <= mule & ~mdstall & ~cancel;
      if (mule) begin
        mul_a <= srcae;
        mul_b <= srcbe;
        mul_f <= funct3e[1:0];
      end
      if (mulm)
        mul_y <= product;
    end
  end

  multiplier u_mul (
    .a      (mul_a),
    .b      (mul_b),
    .funct3 (mul_f),
    .y      (product)
  );

  assign mulresultw = mul_y;

  // ---------------- divide ----------------
  divider u_div (
    .clk     (clk),
    .reset   (reset),
    .req     (dive),
    .advance (~freeze),
    .cancel  (cancel),
    .a       (srcae),
    .b       (srcbe),
    .funct3  (funct3e[1:0]),
    .stall   (mdstall),
    .y       (divresulte)
  );

  // funct3e[2] only says multiply or divide (mule / dive already tell)
  wire unused_bits = &{1'b0, funct3e[2]};

endmodule
