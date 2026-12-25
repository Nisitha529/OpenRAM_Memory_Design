module c_id_iex(
  input              clk,
  input              reset,
  input              clear,
  input              enable,     // CACHE: low while a cache miss freezes the pipeline
  input              jalrd,      // JALR in decode
  input              divd,       // M extension: divide / remainder in decode
  input              validd,     // a real instruction (not a bubble) in decode
  input              excd,       // decode found a trap: illegal, ecall or ebreak
  input       [3:0]  caused,     // its cause
  input              ifaultd,    // ... an instruction access fault: mtval is the PC
  input              mretd,      // mret
  input              csrd,       // CSR instruction
  input              csrwrd,     // ... that writes its CSR
  input              amod,       // A extension: amo*.w, lr.w, sc.w (atomic.v)
  input              lrd,
  input              scd,
  input       [4:0]  funct5d,    // which amo
  input              fenceid,    // fence.i
  input              sretd,      // sret (with mretd)
  input              sfenced,    // sfence.vma
  input       [2:0]  funct3d,    // branch type in decode
  input              regwrited,
  input              memwrited,
  input              jumpd,
  input              branchd,
  input              alusrcad,
  input  [1:0]       alusrcbd,
  input  [1:0]       resultsrcd,
  input  [3:0]       alucontrold,
  output reg         regwritee,
  output reg         memwritee,
  output reg         jumpe,
  output reg         branche,
  output reg         alusrcae,
  output reg  [1:0]  alusrcbe,
  output reg  [1:0]  resultsrce,
  output reg  [3:0]  alucontrole,
  output reg         jalre,      // JALR in execute
  output reg         dive,       // divide / remainder in execute
  output reg         valide,     // a real instruction in execute
  output reg         exce,
  output reg  [3:0]  causee,
  output reg         ifaulte,
  output reg         mrete,
  output reg         csre,
  output reg         csrwre,
  output reg         amoe,
  output reg         lre,
  output reg         sce,
  output reg  [4:0]  funct5e,
  output reg         fenceie,
  output reg         srete,
  output reg         sfencee,
  output reg  [2:0]  funct3e     // branch type in execute
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      regwritee    <= 0;
      memwritee    <= 0;
      jumpe        <= 0;
      branche      <= 0;
      alusrcae     <= 0;
      alusrcbe     <= 0;
      resultsrce   <= 0;
      alucontrole  <= 0;
      jalre        <= 0;
      dive         <= 0;
      valide       <= 0;
      exce         <= 0;
      causee       <= 0;
      ifaulte      <= 0;
      mrete        <= 0;
      csre         <= 0;
      csrwre       <= 0;
      amoe         <= 0;
      lre          <= 0;
      sce          <= 0;
      funct5e      <= 0;
      fenceie      <= 0;
      srete        <= 0;
      sfencee      <= 0;
      funct3e      <= 0;
    end
    else if (enable && clear) begin
      regwritee    <= 0;
      memwritee    <= 0;
      jumpe        <= 0;
      branche      <= 0;
      alusrcae     <= 0;
      alusrcbe     <= 0;
      resultsrce   <= 0;
      alucontrole  <= 0;
      jalre        <= 0;
      dive         <= 0;
      valide       <= 0;
      exce         <= 0;
      causee       <= 0;
      ifaulte      <= 0;
      mrete        <= 0;
      csre         <= 0;
      csrwre       <= 0;
      amoe         <= 0;
      lre          <= 0;
      sce          <= 0;
      funct5e      <= 0;
      fenceie      <= 0;
      srete        <= 0;
      sfencee      <= 0;
      funct3e      <= 0;
    end
    else if (enable) begin
      regwritee    <= regwrited;
      memwritee    <= memwrited;
      jumpe        <= jumpd;
      branche      <= branchd;
      alusrcae     <= alusrcad;
      alusrcbe     <= alusrcbd;
      resultsrce   <= resultsrcd;
      alucontrole  <= alucontrold;
      jalre        <= jalrd;
      dive         <= divd;
      valide       <= validd;
      exce         <= excd;
      causee       <= caused;
      ifaulte      <= ifaultd;
      mrete        <= mretd;
      csre         <= csrd;
      csrwre       <= csrwrd;
      amoe         <= amod;
      lre          <= lrd;
      sce          <= scd;
      funct5e      <= funct5d;
      fenceie      <= fenceid;
      srete        <= sretd;
      sfencee      <= sfenced;
      funct3e      <= funct3d;
    end
  end

endmodule
