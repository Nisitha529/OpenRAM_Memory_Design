// Immediates are sign-extended to the register width. The instruction itself is
// 32 bits at every register width.
module extend #(
  parameter DATA_WIDTH = 32
) (
  input  [31:0] instr,
  input  [2:0]  immsrc,
  output reg [DATA_WIDTH-1:0] immext
);

  always @(*) begin
    case (immsrc)
      // I-type: e.g., addi
      3'b000: immext = {{(DATA_WIDTH-12){instr[31]}}, instr[31:20]};

      // S-type: e.g., sw
      3'b001: immext = {{(DATA_WIDTH-12){instr[31]}}, instr[31:25], instr[11:7]};

      // B-type: e.g., beq
      3'b010: immext = {{(DATA_WIDTH-12){instr[31]}}, instr[7], instr[30:25], instr[11:8], 1'b0};

      // J-type: e.g., jal
      3'b011: immext = {{(DATA_WIDTH-20){instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};

      // U-type: e.g., lui
      3'b100: immext = {{(DATA_WIDTH-32){instr[31]}}, instr[31:12], 12'b0};

      // no immediate: atomics use rs1 itself as the address
      3'b101: immext = {DATA_WIDTH{1'b0}};

      default: immext = {DATA_WIDTH{1'bx}};
    endcase
  end

endmodule
