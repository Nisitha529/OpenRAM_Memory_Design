// ooo_decode.v - what an instruction is, for the out-of-order core (combinational).
//
// It decides which queue the instruction goes to, which registers it uses, and whether it traps.
// The list of legal instructions is the one of the in-order core (rtl/core/controller.v) with
// everything on: RV32IMA, Zicsr, Zifencei, machine, supervisor and user mode.
//
// Every instruction is exactly one of these:
//   to_int   to the integer queue: ALU work, branches, jumps, and CSR instructions
//   to_md    to the multiply / divide queue
//   to_mem   to the memory queue: loads, stores, atomics and fence
//   exc      it traps: illegal, ecall, ebreak, or its fetch failed. It goes nowhere, the
//            reorder buffer only keeps the cause until every older instruction has finished
//   none     wfi (does nothing here), and mret, sret, fence.i, sfence.vma, which act at commit
// sys marks those that must be alone in the core: CSR instructions, mret, sret, fence.i and
// sfence.vma. They wait until everything older has finished, and nothing younger enters before
// they have finished (rule OOO-1).
module ooo_decode (
  input  [31:0] insn,
  input         pfault,       // its fetch had a page fault
  input         afault,       // ... or went to an address with nothing behind it
  input  [1:0]  priv,         // the mode now: 11 machine, 01 supervisor, 00 user
  input         st_tw,        // mstatus.TW, TVM, TSR
  input         st_tvm,
  input         st_tsr,

  output        to_int,
  output        to_md,
  output        to_mem,
  output        exc,
  output [3:0]  cause,
  output [1:0]  tval_sel,     // mtval: 0 zero, 1 the instruction's bits, 2 its PC

  // registers; a number is 0 when the instruction does not use that register
  output [4:0]  rs1,
  output [4:0]  rs2,
  output [4:0]  rd,
  output        wr,           // it writes rd (never x0)
  output reg [31:0] imm,

  // integer queue
  output reg [3:0] aluop,     // as in rtl/core/alu.v
  output [1:0]  asel,         // operand A: 0 rs1, 1 PC, 2 zero
  output        bimm,         // operand B: the immediate
  output [2:0]  ikind,        // IK_*, below
  // memory queue
  output [2:0]  mkind,        // MK_*, below

  output        sys,
  output [2:0]  skind,        // SK_*, below
  output        csr_we        // a CSR instruction that writes its CSR
);
  localparam IK_ALU = 3'd0, IK_BR = 3'd1, IK_JAL = 3'd2, IK_JALR = 3'd3, IK_CSR = 3'd4;
  localparam MK_LOAD = 3'd0, MK_STORE = 3'd1, MK_LR = 3'd2, MK_SC = 3'd3, MK_AMO = 3'd4, MK_FENCE = 3'd5;
  localparam SK_CSR = 3'd0, SK_MRET = 3'd1, SK_SRET = 3'd2, SK_FENCEI = 3'd3, SK_SFENCE = 3'd4;

  localparam ECALL = 32'h0000_0073, EBREAK = 32'h0010_0073, MRET = 32'h3020_0073,
             WFI   = 32'h1050_0073, SRET   = 32'h1020_0073;

  wire [6:0] op = insn[6:0];
  wire [2:0] f3 = insn[14:12];
  wire [6:0] f7 = insn[31:25];

  wire o_load  = (op == 7'b0000011);
  wire o_fence = (op == 7'b0001111);
  wire o_opi   = (op == 7'b0010011);
  wire o_auipc = (op == 7'b0010111);
  wire o_store = (op == 7'b0100011);
  wire o_amo   = (op == 7'b0101111);
  wire o_op    = (op == 7'b0110011);
  wire o_lui   = (op == 7'b0110111);
  wire o_br    = (op == 7'b1100011);
  wire o_jalr  = (op == 7'b1100111);
  wire o_jal   = (op == 7'b1101111);
  wire o_sys   = (op == 7'b1110011);

  wire f7_0   = (f7 == 7'b0000000);
  wire f7_alt = (f7 == 7'b0100000);                 // sub, sra
  wire f7_md  = (f7 == 7'b0000001);
  wire sfence = o_sys && (f3 == 3'b000) && (f7 == 7'b0001001) && (insn[11:7] == 5'd0);

  reg amo_op;                                       // the top five bits name the atomic
  always @(*)
    case (insn[31:27])
      5'b00010: amo_op = (insn[24:20] == 5'd0);     // lr has no second operand
      5'b00011, 5'b00001, 5'b00000, 5'b00100, 5'b01100, 5'b01000,
      5'b10000, 5'b10100, 5'b11000, 5'b11100: amo_op = 1'b1;
      default:  amo_op = 1'b0;
    endcase

  reg legal;
  always @(*)
    case (op)
      7'b0000011: legal = (f3 != 3'b111) && (f3 != 3'b011) && (f3 != 3'b110);
      7'b0001111: legal = (f3 == 3'b000) || (f3 == 3'b001);
      7'b0010011: legal = (f3 == 3'b001) ? f7_0 : (f3 == 3'b101) ? (f7_0 || f7_alt) : 1'b1;
      7'b0010111, 7'b0110111, 7'b1101111: legal = 1'b1;
      7'b0100011: legal = (f3 == 3'b000) || (f3 == 3'b001) || (f3 == 3'b010);
      7'b0110011: legal = f7_0 || f7_md || (f7_alt && (f3 == 3'b000 || f3 == 3'b101));
      7'b0101111: legal = amo_op && (f3 == 3'b010);
      7'b1100011: legal = (f3 != 3'b010) && (f3 != 3'b011);
      7'b1100111: legal = (f3 == 3'b000);
      7'b1110011: legal = (f3 == 3'b000) ? (insn == ECALL || insn == EBREAK || insn == MRET ||
                                            insn == WFI || insn == SRET || sfence)
                                         : (f3 != 3'b100);
      default:    legal = 1'b0;
    endcase

  // The mode may forbid an instruction. The mode read here is the right one: whatever changes it
  // is alone in the core, and what follows is fetched and decoded after the change.
  wire in_m = (priv == 2'b11), in_s = (priv == 2'b01), in_u = (priv == 2'b00);
  wire privbad = ((insn == MRET) && !in_m) ||
                 ((insn == SRET) && (in_u || (in_s && st_tsr))) ||
                 ((insn == WFI)  && (in_u || (!in_m && st_tw))) ||
                 (sfence && (in_u || (in_s && st_tvm)));
  wire bad    = !legal || privbad;
  assign exc   = pfault || afault || bad || (insn == ECALL) || (insn == EBREAK);
  assign cause = pfault ? 4'd12 : afault ? 4'd1 : bad ? 4'd2 : (insn == EBREAK) ? 4'd3 :
                 in_u ? 4'd8 : in_s ? 4'd9 : 4'd11;
  assign tval_sel = (pfault || afault) ? 2'd2 : bad ? 2'd1 : 2'd0;

  wire o_md    = o_op && f7_md;
  wire o_csr   = o_sys && (f3 != 3'b000);
  wire o_fi    = o_fence && (f3 == 3'b001);
  assign to_int = !exc && (o_opi || o_auipc || o_lui || o_br || o_jalr || o_jal || o_csr || (o_op && !o_md));
  assign to_md  = !exc && o_md;
  assign to_mem = !exc && (o_load || o_store || o_amo || (o_fence && !o_fi));
  assign sys    = !exc && (o_csr || o_fi || (insn == MRET) || (insn == SRET) || sfence);
  assign skind  = (insn == MRET) ? SK_MRET : (insn == SRET) ? SK_SRET : o_fi ? SK_FENCEI :
                  o_csr ? SK_CSR : SK_SFENCE;
  // csrrw and csrrwi always write, the others only if rs1 (or the immediate) is not 0
  assign csr_we = o_csr && ((f3[1:0] == 2'b01) || (insn[19:15] != 5'd0));

  // ---------------- registers ----------------
  wire use1 = o_load || o_store || o_amo || o_op || o_opi || o_br || o_jalr || (o_csr && !f3[2]);
  wire use2 = o_store || o_op || o_br || (o_amo && insn[31:27] != 5'b00010);
  assign rs1 = (use1 && !exc) ? insn[19:15] : 5'd0;
  assign rs2 = (use2 && !exc) ? insn[24:20] : 5'd0;
  assign rd  = insn[11:7];
  assign wr  = !exc && (rd != 5'd0) &&
               (o_load || o_amo || o_op || o_opi || o_auipc || o_lui || o_jal || o_jalr || o_csr);

  always @(*)
    case (op)
      7'b0100011: imm = {{20{insn[31]}}, insn[31:25], insn[11:7]};                               // stores
      7'b1100011: imm = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};      // branches
      7'b1101111: imm = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};    // jal
      7'b0110111, 7'b0010111: imm = {insn[31:12], 12'd0};                                        // lui, auipc
      7'b0101111: imm = 32'd0;                                                                   // atomics: rs1 is the address
      default:    imm = {{20{insn[31]}}, insn[31:20]};                                           // the rest; a CSR's number
    endcase

  // ---------------- integer queue ----------------
  assign asel  = o_auipc ? 2'd1 : o_lui ? 2'd2 : 2'd0;
  assign bimm  = !(o_op || o_br);
  assign ikind = o_br ? IK_BR : o_jal ? IK_JAL : o_jalr ? IK_JALR : o_csr ? IK_CSR : IK_ALU;
  always @(*) begin
    aluop = 4'b0000;                                                       // add
    if (o_op || o_opi)
      case (f3)
        3'b000: aluop = (o_op && insn[30]) ? 4'b0001 : 4'b0000;            // sub, add
        3'b001: aluop = 4'b0100;                                           // sll
        3'b010: aluop = 4'b0101;                                           // slt
        3'b011: aluop = 4'b1000;                                           // sltu
        3'b100: aluop = 4'b0110;                                           // xor
        3'b101: aluop = insn[30] ? 4'b1111 : 4'b0111;                      // sra, srl
        3'b110: aluop = 4'b0011;                                           // or
        default: aluop = 4'b0010;                                          // and
      endcase
  end

  // ---------------- memory queue ----------------
  assign mkind = o_load ? MK_LOAD : o_store ? MK_STORE : o_fence ? MK_FENCE :
                 (insn[31:27] == 5'b00010) ? MK_LR : (insn[31:27] == 5'b00011) ? MK_SC : MK_AMO;

endmodule
