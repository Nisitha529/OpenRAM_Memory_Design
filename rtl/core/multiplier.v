// RV32M multiply: mul, mulh, mulhsu, mulhu.
//
// Combinational. It sits in the memory stage: muldiv registers the operands at
// the end of execute, so the whole memory-stage cycle is available for the
// multiply (see muldiv.v).
//
// One 33 x 33 signed multiplier covers all four instructions. Each operand is
// extended by one bit: sign-extended when the instruction treats it as signed,
// zero-extended otherwise. The low 32 bits of the product are the same for every
// signedness, so mul takes p[31:0]; the others take p[63:32].
//
//   funct3   instruction   rs1        rs2
//   000      mul           (any)      (any)      low word
//   001      mulh          signed     signed     high word
//   010      mulhsu        signed     unsigned   high word
//   011      mulhu         unsigned   unsigned   high word
module multiplier (
  input  [31:0] a,        // rs1
  input  [31:0] b,        // rs2
  input  [1:0]  funct3,   // funct3[1:0] of the instruction
  output [31:0] y
);

  wire               a_signed = (funct3 == 2'b01) || (funct3 == 2'b10);
  wire               b_signed = (funct3 == 2'b01);
  wire signed [32:0] sa       = {a_signed & a[31], a};
  wire signed [32:0] sb       = {b_signed & b[31], b};
  wire signed [65:0] p        = sa * sb;

  assign y = (funct3 == 2'b00) ? p[31:0] : p[63:32];

  // p[65:64] only repeat the sign of the product
  wire unused_bits = &{1'b0, p[65:64]};

endmodule
