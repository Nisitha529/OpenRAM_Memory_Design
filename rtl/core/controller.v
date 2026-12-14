module controller(
  input        clk,
  input        reset,
  input  [6:0] op,
  input  [2:0] funct3,
  input        funct7b5,
  input        funct7b0,      // instr[25]: M extension
  input        eqe,          // branch comparator (execute stage)
  input        lte,
  input        ltue,
  input        flushe,
  input        freeze,        // CACHE: hold all pipeline registers
  input        mdstall,       // divide busy: hold execute, bubble into memory
  output       mule,          // M extension: multiply in execute
  output       dive,          // M extension: divide / remainder in execute
  output       resultsrce0,
  output [1:0] resultsrcw,
  output       memwritee,     // CACHE: store in execute (next data request)
  output       memreade,      // CACHE: load in execute
  output       memwritem,
  output       memreadm,      // CACHE: load in memory stage
  output       pcjalsrce,
  output       pcsrce,
  output       alusrcae,
  output [1:0] alusrcbe,
  output       regwritem,
  output       regwritew,
  output [2:0] immsrcd,
  output [3:0] alucontrole,
  output [2:0] funct3e,       // branch type / store size in execute
  output [2:0] funct3w,       // load size and sign in writeback
  output       validw         // a real instruction in writeback (instret)
);

  wire [1:0] aluopd;
  wire [1:0] resultsrcd, resultsrce, resultsrcm;
  wire [1:0] resultsrcmd;     // maindec's choice, before multiplies are marked
  wire [3:0] alucontrold;
  wire       branchd, branche, memwrited, jumpd, jumpe, jalre;
  wire       alusrcad, regwrited, regwritee;
  wire [1:0] alusrcbd;
  wire       branchop;
  wire [2:0] funct3m;
  wire       muldivd;        // M extension instruction (R-type, funct7 = 0000001)
  wire       divd;
  wire       valide, validm;  // real instruction, not a bubble (instret)

  maindec md (
    .op         (op),
    .resultsrc  (resultsrcmd),
    .memwrite   (memwrited),
    .branch     (branchd),
    .alusrca    (alusrcad),
    .alusrcb    (alusrcbd),
    .regwrite   (regwrited),
    .jump       (jumpd),
    .immsrc     (immsrcd),
    .aluop      (aluopd)
  );

  aludec ad (
    .opb5       (op[5]),
    .opb3       (op[3]),
    .funct3     (funct3),
    .funct7b5   (funct7b5),
    .funct7b0   (funct7b0),
    .aluop      (aluopd),
    .alucontrol (alucontrold),
    .aluword    (),             // RV64 only: constant 0 at DATA_WIDTH = 32
    .muldiv     (muldivd)
  );

  // M extension: funct3[2] = 0 multiply (mul mulh mulhsu mulhu),
  //              funct3[2] = 1 divide   (div divu rem remu).
  // Multiplies take their result from the multiplier in writeback: resultsrc 11.
  // Bit 0 of it makes the hazard unit treat a multiply like a load (the product
  // is ready one cycle later than an ALU result). memreade/memreadm compare the
  // whole field with 01, so a multiply is not mistaken for a load.
  // Divides use resultsrc 00: their result leaves execute on the ALU path.
  assign resultsrcd = (muldivd & ~funct3[2]) ? 2'b11 : resultsrcmd;
  assign divd       = muldivd & funct3[2];

  c_id_iex pipreg_d_to_e (
    .clk         (clk),
    .reset       (reset),
    .clear       (flushe),
    .enable      (~freeze & ~mdstall),
    .jalrd       (op == 7'b1100111),
    .divd        (divd),
    // Every 32-bit RISC-V instruction has op[1:0] = 11. A bubble in decode is
    // the all-zero word (if_id clear, or reset), so it is not counted.
    .validd      (op[1:0] == 2'b11),
    .funct3d     (funct3),
    .regwrited   (regwrited),
    .memwrited   (memwrited),
    .jumpd       (jumpd),
    .branchd     (branchd),
    .alusrcad    (alusrcad),
    .alusrcbd    (alusrcbd),
    .resultsrcd  (resultsrcd),
    .alucontrold (alucontrold),
    .regwritee   (regwritee),
    .memwritee   (memwritee),
    .jumpe       (jumpe),
    .branche     (branche),
    .alusrcae    (alusrcae),
    .alusrcbe    (alusrcbe),
    .resultsrce  (resultsrce),
    .alucontrole (alucontrole),
    .jalre       (jalre),
    .dive        (dive),
    .valide      (valide),
    .funct3e     (funct3e)
  );

  // While a divide runs, execute holds it and the memory stage gets bubbles.
  c_iex_im pipreg_e_to_m (
    .clk         (clk),
    .reset       (reset),
    .clear       (mdstall),
    .enable      (~freeze),
    .regwritee   (regwritee),
    .memwritee   (memwritee),
    .resultsrce  (resultsrce),
    .funct3e     (funct3e),
    .valide      (valide),
    .regwritem   (regwritem),
    .memwritem   (memwritem),
    .resultsrcm  (resultsrcm),
    .funct3m     (funct3m),
    .validm      (validm)
  );

  c_im_iw pipreg_m_to_w (
    .clk         (clk),
    .reset       (reset),
    .enable      (~freeze),
    .regwritem   (regwritem),
    .resultsrcm  (resultsrcm),
    .funct3m     (funct3m),
    .validm      (validm),
    .regwritew   (regwritew),
    .resultsrcw  (resultsrcw),
    .funct3w     (funct3w),
    .validw      (validw)
  );

  assign resultsrce0  = resultsrce[0];
  assign mule         = (resultsrce == 2'b11);
  // Branch condition, resolved in execute with the execute-stage funct3 (the
  // original used the decode-stage one, i.e. the *next* instruction's), from
  // the dedicated comparator in the datapath:
  //   000 beq  001 bne  100 blt  101 bge  110 bltu  111 bgeu
  // Bit 0 of funct3 inverts the condition.
  reg cond;
  always @(*) begin
    case (funct3e[2:1])
      2'b00:   cond = eqe;
      2'b10:   cond = lte;
      2'b11:   cond = ltue;
      default: cond = 1'b0;
    endcase
  end
  assign branchop     = cond ^ funct3e[0];
  assign pcsrce       = (branche & branchop) | jumpe;
  // FIX: select the JALR target (rs1 + imm) when the JALR is in *execute*.
  // The original decoded this from the decode-stage opcode, so JALR jumped to
  // PC + imm unless another JALR happened to be in decode at the same time.
  assign pcjalsrce    = jalre;
  assign memreade     = (resultsrce == 2'b01);
  assign memreadm     = (resultsrcm == 2'b01);

endmodule
