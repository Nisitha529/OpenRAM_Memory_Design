module datapath #(
  parameter DATA_WIDTH = 32,
  parameter [DATA_WIDTH-1:0] HART_ID     = {DATA_WIDTH{1'b0}},  // mhartid (csr.v)
  parameter [DATA_WIDTH-1:0] RESET_PC    = {DATA_WIDTH{1'b0}},  // first instruction
  parameter [DATA_WIDTH-1:0] MTVEC_RESET = {DATA_WIDTH{1'b0}},  // trap handler until software sets one
  parameter EN_M = 1,          // multiply and divide
  parameter EN_A = 1,          // atomics
  parameter EN_S = 0,          // supervisor mode
  parameter EN_U = 0,          // user mode
  parameter EN_TRACE = 0       // trace port (trace.v)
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
  output            mdstall,      // divide busy: hold F/D/E, bubble into M
  input             vmstall,      // a load or store waits for its translation: the same,
                                  // and execute keeps its forwarded operands
  // traps (see controller.v and csr.v)
  output            validd,       // decode holds a fetched instruction
  output            ifaultd,      // ... fetched from an address with nothing behind it
  output            misal_e,      // execute: load / store address not aligned to its size
  output            tgtmis_e,     // execute: branch / jump target not 4-byte aligned
  output            csr_exists_e, // execute: the CSR exists
  output            csr_ro_e,     // execute: ... and is read-only
  output            csr_ok_e,     // execute: ... and the current mode may use it
  output     [1:0]  priv,         // the mode now (csr.v)
  output            st_tw,        // mstatus.TW
  output            st_tvm,       // mstatus.TVM
  output            st_tsr,       // mstatus.TSR
  output     [DATA_WIDTH-1:0] satp,  // for the address translation (dmmu.v)
  output            mprv,
  output     [1:0]  mpp,
  output            sum,
  output            mxr,
  output            satp_wr,      // a satp write commits now
  input             sret_m,       // the return in the memory stage is an sret
  input             exc_e,        // execute: the instruction traps
  input      [2:0]  tvalsel_e,    // ... and its mtval
  input             redirect,     // commit point: fetch from redirectpc, drop F/D/E
  input             trap_m,       // ... the instruction there traps
  input             mret_m,       // ... it is an mret
  input      [3:0]  causem,
  input             commit_m,
  input             retire,
  input             csr_we,
  input             trap_now,
  input             mret_now,
  input             intm,         // the trap in the memory stage is an interrupt
  input             irq_e,        // an interrupt is taken on the instruction in execute now
  input             irq_software, // interrupt inputs (csr.v)
  input             irq_timer,
  input             irq_external,
  input             irq_s_external, // SEIP, from the interrupt controller's supervisor context
  output            irq_valid,    // an enabled interrupt is pending
  output     [3:0]  irq_code,
  output            eqe,          // TIMING: rs1 == rs2 (forwarded operands)
  output            lte,          // TIMING: rs1 <  rs2, signed
  output            ltue,         // TIMING: rs1 <  rs2, unsigned
  output     [DATA_WIDTH-1:0] pcf,
  input      [31:0] instrf,
  input      [63:0] mtime,        // the CLINT's mtime, for the time CSR
  input             ifault,       // instrf comes from an address with nothing behind it
  input             ipfault,      // ... or its fetch had a page fault (mmu.v, EN_S)
  input             fmiss,        // the fetch at pcf missed the instruction TLB: send decode a
                                  // bubble and fetch pcf again
  output            ipfaultd,     // decode: its fetch had a page fault
  output     [31:0] instrd,
  output     [DATA_WIDTH-1:0] aluresultm,
  output     [DATA_WIDTH-1:0] writedatam,   // store data in its byte lanes
  output     [DATA_WIDTH/8-1:0] wmaskm,       // store byte mask (memory stage)
  input      [DATA_WIDTH-1:0] readdatam,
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
  input             freeze,       // CACHE, atomics: hold all pipeline registers
  output     [DATA_WIDTH-1:0] imem_addr,    // CACHE: fetch address for the next cycle
  output     [DATA_WIDTH-1:0] aluresulte,   // CACHE: data address for the next cycle
  output     [DATA_WIDTH-1:0] storedatae,   // CACHE: store data for the next cycle (byte lanes)
  output     [DATA_WIDTH/8-1:0] wmaske,       // CACHE: store byte mask for the next cycle
  // trace port (trace.v); all zero without EN_TRACE
  input             memreadm,     // it reads memory (an amo*.w reads and writes)
  input             memwritem,
  input      [DATA_WIDTH-1:0] storedatam,   // what is written (atomic.v computes it for amo*.w)
  output trace_valid,
  output [DATA_WIDTH-1:0] trace_pc,
  output [31:0] trace_insn,
  output trace_trap,
  output trace_interrupt,
  output [3:0] trace_cause,
  output [DATA_WIDTH-1:0] trace_tval,
  output [4:0] trace_rd,
  output [DATA_WIDTH-1:0] trace_rd_data,
  output trace_load,
  output trace_store,
  output [DATA_WIDTH-1:0] trace_addr,
  output [DATA_WIDTH/8-1:0] trace_mask,
  output [DATA_WIDTH-1:0] trace_store_data
);

  wire [DATA_WIDTH-1:0] pcd, pce, aluresultw, readdataw, loaddataw;
  wire [DATA_WIDTH-1:0] writedatae;         // rs2 after forwarding
  wire [DATA_WIDTH-1:0] pcnextf, pcplus4f, pcplus4d, pcplus4e, pcplus4m, pcplus4w;
  wire [DATA_WIDTH-1:0] pctargete, branjumptargete;
  wire [DATA_WIDTH-1:0] immextd, immexte;
  wire [DATA_WIDTH-1:0] srcaefor, srcae, srcbe;
  wire [DATA_WIDTH-1:0] rd1d, rd2d, rd1e, rd2e;
  wire [DATA_WIDTH-1:0] resultw;
  wire [DATA_WIDTH-1:0] divresulte, exresulte, mulresultw;
  wire [DATA_WIDTH-1:0] csrdatae;
  wire [31:0] instre;             // an instruction has 32 bits at every width
  wire [DATA_WIDTH-1:0] xdatae, xdatam, pcnormal, redirectpc, mtvec, mepc, tvec, sepc;
  wire unused_mtvec = &{1'b0, mtvec};
  wire estall = mdstall | vmstall;                         // execute holds, memory gets bubbles
  wire fstall = fmiss & ~pcsrce;                           // a taken branch moves fetch anyway
  wire [DATA_WIDTH-1:0] csrsrce, csrwdatae, tvale, csrrmwe;
  wire [11:0] csraddrm;
  wire [4:0]  rdd;

  localparam [DATA_WIDTH-1:0] PC_STEP = 4;   // bytes per instruction

  // fetch stage
  // FIX: jalr clears bit 0 of rs1 + imm, as the RISC-V specification requires.
  // The fetch address ignores that bit, so an odd PC went unnoticed until auipc,
  // a link address or a branch target was computed from it.
  mux2 #(.DATA_WIDTH(DATA_WIDTH)) u_jal_r(
    .d0       (pctargete),
    .d1       ({aluresulte[DATA_WIDTH-1:1], 1'b0}),
    .s        (pcjalsrce),
    .y        (branjumptargete)
  );

  mux2 #(.DATA_WIDTH(DATA_WIDTH)) u_pcmux(
    .d0       (pcplus4f),
    .d1       (branjumptargete),
    .s        (pcsrce),
    .y        (pcnormal)
  );

  // A redirect from the commit point wins over everything in the younger stages:
  // a trap goes to the handler (mtvec, or stvec when it is delegated), mret back to mepc,
  // sret to sepc, a CSR write, fence.i or sfence.vma to the next instruction (fetched
  // again, so that it sees the new state).
  assign redirectpc = trap_m ? tvec : (mret_m ? (sret_m ? sepc : mepc) : pcplus4m);
  assign pcnextf    = redirect ? redirectpc : pcnormal;

  flopenr #(.DATA_WIDTH(DATA_WIDTH), .RESET_VALUE(RESET_PC)) u_if(
    .clk      (clk),
    .reset    (reset),
    .en       (redirect | (~stallf & ~freeze & ~estall & ~fstall)),
    .d        (pcnextf),
    .q        (pcf)
  );

  // CACHE: a synchronous memory needs the address one cycle early. That is the
  // next PC, unless the PC is being held (load-use stall, cache freeze or a
  // running divide) and no redirect overrides the hold.
  assign imem_addr = (freeze | (~redirect & (stallf | estall | fstall))) ? pcf : pcnextf;

  adder #(.DATA_WIDTH(DATA_WIDTH)) u_pcadd4(
    .a        (pcf),
    .b        (PC_STEP),
    .y        (pcplus4f)
  );

  // if-id
  if_id #(.DATA_WIDTH(DATA_WIDTH)) u_if_id(
    .clk       (clk),
    .reset     (reset),
    .clear     (flushd | redirect | fmiss),
    .enable    (redirect | (~stalld & ~freeze & ~estall)),
    .instrf    (instrf),
    .pcf       (pcf),
    .pcplus4f  (pcplus4f),
    .validd    (validd),
    .instrd    (instrd),
    .pcd       (pcd),
    .pcplus4d  (pcplus4d),
    .faultf    (ifault),
    .faultd    (ifaultd),
    .pfaultf   (ipfault),
    .pfaultd   (ipfaultd)
  );

  assign rs1d = instrd[19:15];
  assign rs2d = instrd[24:20];
  assign rdd  = instrd[11:7];

  regfile #(.DATA_WIDTH(DATA_WIDTH)) u_rf(
    .clk   (clk),
    .we3   (regwritew),
    .a1    (rs1d),
    .a2    (rs2d),
    .a3    (rdw),
    .wd3   (resultw),
    .rd1   (rd1d),
    .rd2   (rd2d)
  );

  extend #(.DATA_WIDTH(DATA_WIDTH)) u_ext(
    // FIX: extend indexes the full instruction (instr[31], instr[31:20], ...),
    // so it must get all 32 bits. Passing instrd[31:7] shifted every immediate.
    .instr   (instrd),
    .immsrc  (immsrcd),
    .immext  (immextd)
  );

  // id-ex
  id_iex #(.DATA_WIDTH(DATA_WIDTH)) u_id_iex(
    .clk        (clk),
    .reset      (reset),
    .clear      (flushe | redirect),
    .enable     (redirect | (~freeze & ~estall)),
    .refresh    (vmstall & ~freeze),
    .rd1f       (srcaefor),
    .rd2f       (writedatae),
    .instrd     (instrd),
    .instre     (instre),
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

  mux3 #(.DATA_WIDTH(DATA_WIDTH)) u_forwardae(
    .d0  (rd1e),
    .d1  (resultw),
    .d2  (aluresultm),
    .s   (forwardae),
    .y   (srcaefor)
  );

  mux2 #(.DATA_WIDTH(DATA_WIDTH)) u_srcamux(
    .d0  (srcaefor),
    .d1  ({DATA_WIDTH{1'b0}}),
    .s   (alusrcae),
    .y   (srcae)
  );

  mux3 #(.DATA_WIDTH(DATA_WIDTH)) u_forwardbe(
    .d0  (rd2e),
    .d1  (resultw),
    .d2  (aluresultm),
    .s   (forwardbe),
    .y   (writedatae)
  );

  // CSRs: read in execute (addressed by the I-type immediate), written at the
  // commit point together with the trap state (csr.v).
  csr #(
    .DATA_WIDTH  (DATA_WIDTH),
    .HART_ID     (HART_ID),
    .MTVEC_RESET (MTVEC_RESET),
    .EN_M        (EN_M),
    .EN_A        (EN_A),
    .EN_S        (EN_S),
    .EN_U        (EN_U)
  ) u_csr(
    .clk      (clk),
    .reset    (reset),
    .raddr    (immexte[11:0]),
    .rdata    (csrdatae),
    .rdata_rmw (csrrmwe),
    .exists   (csr_exists_e),
    .readonly (csr_ro_e),
    .commit_m (commit_m),
    .retire   (retire),
    .we       (csr_we),
    .waddr    (csraddrm),
    .wdata    (xdatam),
    .trap     (trap_now),
    .cause    (causem),
    .epc      (pcplus4m - PC_STEP),
    .tval     (xdatam),
    .mret     (mret_now & ~sret_m),
    .sret     (mret_now & sret_m),
    .intr     (intm),
    .irq_software (irq_software),
    .irq_timer    (irq_timer),
    .irq_external (irq_external),
    .irq_s_external (irq_s_external),
    .irq_valid    (irq_valid),
    .irq_code     (irq_code),
    .priv         (priv),
    .tw           (st_tw),
    .tvm          (st_tvm),
    .tsr          (st_tsr),
    .allowed      (csr_ok_e),
    .mtvec    (mtvec),
    .tvec     (tvec),
    .mepc     (mepc),
    .sepc     (sepc),
    .satp     (satp),
    .mprv     (mprv),
    .mpp      (mpp),
    .sum      (sum),
    .mxr      (mxr),
    .satp_wr  (satp_wr),
    .mtime    (mtime)
  );

  // Value a CSR instruction writes: rs1 or the 5-bit immediate (funct3[2]),
  // written as is (csrrw), set into the old value (csrrs) or cleared from it (csrrc).
  assign csrsrce   = funct3e[2] ? {{(DATA_WIDTH-5){1'b0}}, rs1e} : srcaefor;
  assign csrwdatae = (funct3e[1:0] == 2'b01) ? csrsrce :
                     (funct3e[1:0] == 2'b10) ? (csrrmwe | csrsrce) : (csrrmwe & ~csrsrce);

  // alusrcb: 00 rs2, 01 immediate, 10 PC target (auipc), 11 CSR value
  mux4 #(.DATA_WIDTH(DATA_WIDTH)) u_srcbmux(
    .d0  (writedatae),
    .d1  (immexte),
    .d2  (pctargete),
    .d3  (csrdatae),
    .s   (alusrcbe),
    .y   (srcbe)
  );

  adder #(.DATA_WIDTH(DATA_WIDTH)) u_pcaddbranch(
    .a  (pce),
    .b  (immexte),
    .y  (pctargete)
  );

  alu #(.DATA_WIDTH(DATA_WIDTH)) u_alu(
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

  // Traps found in execute (controller.v combines them): a load or store address
  // that is not aligned to its size, and a taken branch or jump to an address that
  // is not 4-byte aligned. mtval: the instruction bits (illegal instruction), the
  // address, the target, or the PC (instruction access fault); the controller selects.
  assign misal_e  = (funct3e[1:0] == 2'b01 && aluresulte[0]) ||
                    (funct3e[1:0] == 2'b10 && aluresulte[1:0] != 2'b00) ||
                    (DATA_WIDTH == 64 && funct3e[1:0] == 2'b11 && aluresulte[2:0] != 3'b000);
  assign tgtmis_e = branjumptargete[1];
  assign tvale    = (tvalsel_e == 3'b001) ? {{(DATA_WIDTH-32){1'b0}}, instre} :
                    (tvalsel_e == 3'b010) ? aluresulte :
                    (tvalsel_e == 3'b011) ? branjumptargete :
                    (tvalsel_e == 3'b100) ? pce : {DATA_WIDTH{1'b0}};
  // One register carries mtval for a trapping instruction, or else the CSR value
  assign xdatae   = exc_e ? tvale : csrwdatae;

  // M extension: multiply (execute -> memory -> writeback) and divide (held in
  // execute until done), see muldiv.v. Both take the forwarded rs1 / rs2.
  generate
  if (EN_M != 0) begin : g_muldiv
    muldiv u_muldiv(
      .clk         (clk),
      .reset       (reset),
      .freeze      (freeze),
      .mule        (mule),
      .dive        (dive),
      .cancel      (redirect | irq_e),   // a trap, mret, CSR write or interrupt drops execute (rule 6)
      .funct3e     (funct3e),
      .srcae       (srcaefor),
      .srcbe       (writedatae),
      .mdstall     (mdstall),
      .divresulte  (divresulte),
      .mulresultw  (mulresultw)
    );
  end else begin : g_no_muldiv
    // the decoder reports these instructions as illegal, so mule and dive stay 0
    wire unused_bits = &{1'b0, mule};
    assign mdstall    = 1'b0;
    assign divresulte = {DATA_WIDTH{1'b0}};
    assign mulresultw = {DATA_WIDTH{1'b0}};
  end
  endgenerate

  // A finished divide leaves execute with its result in place of the ALU's.
  // Only the E/M register sees this mux: the data address (aluresulte) and
  // the JALR target keep coming straight from the ALU.
  assign exresulte = dive ? divresulte : aluresulte;

  // ex-mem
  iex_imem #(.DATA_WIDTH(DATA_WIDTH)) u_iex_imem(
    .clk         (clk),
    .reset       (reset),
    .enable      (~freeze),
    .aluresulte  (exresulte),
    .writedatae  (storedatae),
    .wmaske      (wmaske),
    .rde         (rde),
    .pcplus4e    (pcplus4e),
    .xdatae      (xdatae),
    .csraddre    (immexte[11:0]),
    .xdatam      (xdatam),
    .csraddrm    (csraddrm),
    .aluresulm   (aluresultm),
    .writedatm   (writedatam),
    .wmaskm      (wmaskm),
    .rdm         (rdm),
    .pcplus4m    (pcplus4m)
  );

  // mem-wb
  imem_iw #(.DATA_WIDTH(DATA_WIDTH)) u_imem_iw(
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
  mux4 #(.DATA_WIDTH(DATA_WIDTH)) u_resultmux(
    .d0  (aluresultw),
    .d1  (loaddataw),
    .d2  (pcplus4w),
    .d3  (mulresultw),
    .s   (resultsrcw),
    .y   (resultw)
  );

  // Trace port: watches the commit point and writeback, changes nothing
  generate
  if (EN_TRACE != 0) begin : g_trace
    trace #(.DATA_WIDTH(DATA_WIDTH)) u_trace(
      .clk         (clk),
      .reset       (reset),
      .freeze      (freeze),
      .instre      (instre),
      .commit_m    (commit_m),
      .trap_m      (trap_m),
      .intm        (intm),
      .causem      (causem),
      .tvalm       (xdatam),
      .memreadm    (memreadm),
      .memwritem   (memwritem),
      .writedatam  (storedatam),
      .wmaskm      (wmaskm),
      .pcplus4w    (pcplus4w),
      .aluresultw  (aluresultw),
      .regwritew   (regwritew),
      .rdw         (rdw),
      .resultw     (resultw),
      .valid       (trace_valid),
      .pc          (trace_pc),
      .insn        (trace_insn),
      .trap        (trace_trap),
      .interrupt   (trace_interrupt),
      .cause       (trace_cause),
      .tval        (trace_tval),
      .rd          (trace_rd),
      .rd_data     (trace_rd_data),
      .load        (trace_load),
      .store       (trace_store),
      .addr        (trace_addr),
      .mask        (trace_mask),
      .store_data  (trace_store_data)
    );
  end else begin : g_no_trace
    wire unused_bits = &{1'b0, memreadm, memwritem, storedatam};
    assign trace_valid      = 1'b0;
    assign trace_pc         = {DATA_WIDTH{1'b0}};
    assign trace_insn       = 32'd0;
    assign trace_trap       = 1'b0;
    assign trace_interrupt  = 1'b0;
    assign trace_cause      = 4'd0;
    assign trace_tval       = {DATA_WIDTH{1'b0}};
    assign trace_rd         = 5'd0;
    assign trace_rd_data    = {DATA_WIDTH{1'b0}};
    assign trace_load       = 1'b0;
    assign trace_store      = 1'b0;
    assign trace_addr       = {DATA_WIDTH{1'b0}};
    assign trace_mask       = {(DATA_WIDTH/8){1'b0}};
    assign trace_store_data = {DATA_WIDTH{1'b0}};
  end
  endgenerate

endmodule
