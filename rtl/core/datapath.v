module datapath #(
  parameter HART_ID = 0        // mhartid (csr.v)
) (
  input             clk,
  input             reset,
  input      [1:0]  resultsrcw,
  input             pcjalsrce,
  input             pcsrce,
  input             alusrcae,
  input      [1:0]  alusrcbe,
  input             regwritew,
  input      [2:0]  immsrcd,
  input      [3:0]  alucontrole,
  input      [2:0]  funct3e,      // store size (sb/sh/sw) in execute
  input      [2:0]  funct3w,      // load size and sign in writeback
  input             mule,         // M extension: multiply in execute
  input             dive,         // M extension: divide / remainder in execute
  input             validw,       // a real instruction in writeback (instret)
  output            mdstall,      // divide busy: hold F/D/E, bubble into M
  output            eqe,          // TIMING: rs1 == rs2 (forwarded operands)
  output            lte,          // TIMING: rs1 <  rs2, signed
  output            ltue,         // TIMING: rs1 <  rs2, unsigned
  output     [31:0] pcf,
  input      [31:0] instrf,
  output     [31:0] instrd,
  output     [31:0] aluresultm,
  output     [31:0] writedatam,   // store data in its byte lanes
  output     [3:0]  wmaskm,       // store byte mask (memory stage)
  input      [31:0] readdatam,
  input      [1:0]  forwardae,
  input      [1:0]  forwardbe,
  output     [4:0]  rs1d,
  output     [4:0]  rs2d,
  output     [4:0]  rs1e,
  output     [4:0]  rs2e,
  output     [4:0]  rde,
  output     [4:0]  rdm,
  output     [4:0]  rdw,
  input             stalld,
  input             stallf,
  input             flushd,
  input             flushe,
  input             freeze,       // CACHE: hold all pipeline registers
  output     [31:0] imem_addr,    // CACHE: fetch address for the next cycle
  output     [31:0] aluresulte,   // CACHE: data address for the next cycle
  output     [31:0] storedatae,   // CACHE: store data for the next cycle (byte lanes)
  output     [3:0]  wmaske        // CACHE: store byte mask for the next cycle
);

  wire [31:0] pcd, pce, aluresultw, readdataw, loaddataw;
  wire [31:0] writedatae;         // rs2 after forwarding
  wire [31:0] pcnextf, pcplus4f, pcplus4d, pcplus4e, pcplus4m, pcplus4w;
  wire [31:0] pctargete, branjumptargete;
  wire [31:0] immextd, immexte;
  wire [31:0] srcaefor, srcae, srcbe;
  wire [31:0] rd1d, rd2d, rd1e, rd2e;
  wire [31:0] resultw;
  wire [31:0] divresulte, exresulte, mulresultw;
  wire [31:0] csrdatae;
  wire [4:0]  rdd;

  // fetch stage
  // FIX: jalr clears bit 0 of rs1 + imm, as the RISC-V specification requires.
  // The fetch address ignores that bit, so an odd PC went unnoticed until auipc,
  // a link address or a branch target was computed from it.
  mux2 u_jal_r(
    .d0       (pctargete),
    .d1       ({aluresulte[31:1], 1'b0}),
    .s        (pcjalsrce),
    .y        (branjumptargete)
  );

  mux2 u_pcmux(
    .d0       (pcplus4f),
    .d1       (branjumptargete),
    .s        (pcsrce),
    .y        (pcnextf)
  );

  flopenr u_if(
    .clk      (clk),
    .reset    (reset),
    .en       (~stallf & ~freeze & ~mdstall),
    .d        (pcnextf),
    .q        (pcf)
  );

  // CACHE: a synchronous memory needs the address one cycle early. That is the
  // next PC, unless the PC is being held (load-use stall, cache freeze or a
  // running divide).
  assign imem_addr = (stallf | freeze | mdstall) ? pcf : pcnextf;

  adder u_pcadd4(
    .a        (pcf),
    .b        (32'd4),
    .y        (pcplus4f)
  );

  // if-id
  if_id u_if_id(
    .clk       (clk),
    .reset     (reset),
    .clear     (flushd),
    .enable    (~stalld & ~freeze & ~mdstall),
    .instrf    (instrf),
    .pcf       (pcf),
    .pcplus4f  (pcplus4f),
    .instrd    (instrd),
    .pcd       (pcd),
    .pcplus4d  (pcplus4d)
  );

  assign rs1d = instrd[19:15];
  assign rs2d = instrd[24:20];
  assign rdd  = instrd[11:7];

  regfile u_rf(
    .clk   (clk),
    .we3   (regwritew),
    .a1    (rs1d),
    .a2    (rs2d),
    .a3    (rdw),
    .wd3   (resultw),
    .rd1   (rd1d),
    .rd2   (rd2d)
  );

  extend u_ext(
    // FIX: extend indexes the full instruction (instr[31], instr[31:20], ...),
    // so it must get all 32 bits. Passing instrd[31:7] shifted every immediate.
    .instr   (instrd),
    .immsrc  (immsrcd),
    .immext  (immextd)
  );

  // id-ex
  id_iex u_id_iex(
    .clk        (clk),
    .reset      (reset),
    .clear      (flushe),
    .enable     (~freeze & ~mdstall),
    .rd1d       (rd1d),
    .rd2d       (rd2d),
    .pcd        (pcd),
    .rs1d       (rs1d),
    .rs2d       (rs2d),
    .rdd        (rdd),
    .immextd    (immextd),
    .pcplus4d   (pcplus4d),
    .rd1e       (rd1e),
    .rd2e       (rd2e),
    .pce        (pce),
    .rs1e       (rs1e),
    .rs2e       (rs2e),
    .rde        (rde),
    .immexte    (immexte),
    .pcplus4e   (pcplus4e)
  );

  mux3 u_forwardae(
    .d0  (rd1e),
    .d1  (resultw),
    .d2  (aluresultm),
    .s   (forwardae),
    .y   (srcaefor)
  );

  mux2 u_srcamux(
    .d0  (srcaefor),
    .d1  (32'b0),
    .s   (alusrcae),
    .y   (srcae)
  );

  mux3 u_forwardbe(
    .d0  (rd2e),
    .d1  (resultw),
    .d2  (aluresultm),
    .s   (forwardbe),
    .y   (writedatae)
  );

  // CSR read: the counters and mhartid, addressed by the I-type immediate.
  // An instruction retires when it leaves writeback (valid, not frozen).
  csr #(.HART_ID(HART_ID)) u_csr(
    .clk     (clk),
    .reset   (reset),
    .addr    (immexte[11:0]),
    .retire  (validw & ~freeze),
    .rdata   (csrdatae)
  );

  // alusrcb: 00 rs2, 01 immediate, 10 PC target (auipc), 11 CSR value
  mux4 u_srcbmux(
    .d0  (writedatae),
    .d1  (immexte),
    .d2  (pctargete),
    .d3  (csrdatae),
    .s   (alusrcbe),
    .y   (srcbe)
  );

  adder u_pcaddbranch(
    .a  (pce),
    .b  (immexte),
    .y  (pctargete)
  );

  alu u_alu(
    .srca       (srcae),
    .srcb       (srcbe),
    .alucontrol (alucontrole),
    .aluresult  (aluresulte)
  );

  // TIMING: dedicated branch comparator. Deciding branches from the ALU meant
  // a 32-bit subtract followed by a 32-bit zero detect on the path to the next
  // fetch address (the critical path after layout). Equality is only XORs and
  // a reduction tree, and the less-than compares run in parallel with the ALU.
  assign eqe  = (srcaefor == writedatae);
  assign lte  = ($signed(srcaefor) < $signed(writedatae));
  assign ltue = (srcaefor < writedatae);

  // sb / sh / sw: copy rs2 into its byte lanes and build the byte mask.
  // Only the mask depends on the address (its low two bits).
  store_align u_store_align(
    .size      (funct3e[1:0]),
    .addr      (aluresulte[1:0]),
    .wdata_in  (writedatae),
    .wdata     (storedatae),
    .wmask     (wmaske)
  );

  // M extension: multiply (execute -> memory -> writeback) and divide (held in
  // execute until done), see muldiv.v. Both take the forwarded rs1 / rs2.
  muldiv u_muldiv(
    .clk         (clk),
    .reset       (reset),
    .freeze      (freeze),
    .mule        (mule),
    .dive        (dive),
    .cancel      (1'b0),        // nothing cancels execute yet; traps will (docs/ROADMAP.md)
    .funct3e     (funct3e),
    .srcae       (srcaefor),
    .srcbe       (writedatae),
    .mdstall     (mdstall),
    .divresulte  (divresulte),
    .mulresultw  (mulresultw)
  );

  // A finished divide leaves execute with its result in place of the ALU's.
  // Only the E/M register sees this mux: the data address (aluresulte) and
  // the JALR target keep coming straight from the ALU.
  assign exresulte = dive ? divresulte : aluresulte;

  // ex-mem
  iex_imem u_iex_imem(
    .clk         (clk),
    .reset       (reset),
    .enable      (~freeze),
    .aluresulte  (exresulte),
    .writedatae  (storedatae),
    .wmaske      (wmaske),
    .rde         (rde),
    .pcplus4e    (pcplus4e),
    .aluresulm   (aluresultm),
    .writedatm   (writedatam),
    .wmaskm      (wmaskm),
    .rdm         (rdm),
    .pcplus4m    (pcplus4m)
  );

  // mem-wb
  imem_iw u_imem_iw(
    .clk         (clk),
    .reset       (reset),
    .enable      (~freeze),
    .aluresultm  (aluresultm),
    .readdatam   (readdatam),
    .rdm         (rdm),
    .pcplus4m    (pcplus4m),
    .aluresultw  (aluresultw),
    .readdataw   (readdataw),
    .rdw         (rdw),
    .pcplus4w    (pcplus4w)
  );

  // lb / lh / lw / lbu / lhu: memory returns the aligned word; pick and extend
  // the byte or half-word here, after the M/W register, so the logic is not
  // on the cache's read-data path.
  load_extend u_load_extend(
    .funct3  (funct3w),
    .addr    (aluresultw[1:0]),
    .rdata   (readdataw),
    .y       (loaddataw)
  );

  // resultsrc: 00 ALU (and divide), 01 load, 10 PC + 4 (jal / jalr), 11 multiply
  mux4 u_resultmux(
    .d0  (aluresultw),
    .d1  (loaddataw),
    .d2  (pcplus4w),
    .d3  (mulresultw),
    .s   (resultsrcw),
    .y   (resultw)
  );

endmodule
