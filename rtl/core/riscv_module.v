/*
  Name: RISC V RV32IM
  Description: RV32IM, Zicsr, machine mode with precise traps
               5 stage pipeline
               Hazard Unit is present for handling both control and data hazards

  M extension (mul mulh mulhsu mulhu div divu rem remu), see muldiv.v:
    multiply  2 cycles (operands registered in execute, multiplied in the
              memory stage); the next instruction waits one cycle if it needs
              the product, as after a load
    divide    33 cycles in execute; the stages behind it hold, the ones ahead
              drain. Divide by zero and -2^31 / -1 give the results the RISC-V
              specification defines (there are no traps)

  Traps (docs/core_roadmap_proposal.md, section 4): illegal instructions, ecall,
  ebreak, misaligned loads, stores and jump targets, and bad CSR accesses trap to
  mtvec. Faults are found by the end of execute and taken at the memory stage,
  the commit point: older instructions finish, the faulty one and everything
  younger have no effect, and a request leaving execute in that cycle is
  blocked. mret and CSR writes also commit there and refetch what follows.
  CSRs: csr.v (machine mode: mstatus, misa, mie, mtvec, mscratch, mepc, mcause,
  mtval, mip, the counters, the ID registers).

  Loads and stores of bytes and half-words (lb lh lbu lhu sb sh):
    writedatam / dreq_wdata carry the store data already copied into its byte
    lanes, and wmaskm / dreq_wmask say which bytes to write (bit i = byte i).
    Memory always returns the aligned word; the core picks and extends the
    byte or half-word itself. Misaligned accesses trap.

  CACHE: extra ports for synchronous memories / caches (answer one cycle later).
    freeze        - hold the whole pipeline (a cache has not answered yet)
    imem_addr     - fetch address for the next cycle; instrf must hold its
                    instruction in the next cycle
    dreq_*        - data request for the next cycle; readdatam must hold the
                    load result in the next cycle
  With freeze = 0 and the original combinational imem/dmem (pcf, aluresultm,
  memwritem ports) the core behaves exactly as before.
*/

module riscv_module #(
  parameter HART_ID = 0         // core ID, read as the mhartid CSR
) (
  input  clk,
  input  reset,
  output [31:0] pcf,
  input  [31:0] instrf,
  output        memwritem,
  output [31:0] aluresultm,
  output [31:0] writedatam,
  output [3:0]  wmaskm,
  input  [31:0] readdatam,
  // CACHE ports
  input         freeze,
  output [31:0] imem_addr,
  output        memreadm,
  output        dreq_we,
  output        dreq_re,
  output [31:0] dreq_addr,
  output [31:0] dreq_wdata,
  output [3:0]  dreq_wmask
);

  wire        alusrcae;
  wire        regwritem;
  wire        regwritew;
  wire        eqe, lte, ltue;
  wire        pcjalsrce;
  wire        pcsrce;
  wire [1:0]  alusrcbe;
  wire        stalld;
  wire        stallf;
  wire        flushd;
  wire        flushe;
  wire        resultsrce0;
  wire [1:0]  resultsrcw;
  wire [2:0]  immsrcd;
  wire [3:0]  alucontrole;
  wire [31:0] instrd;
  wire [4:0]  rs1d, rs2d, rs1e, rs2e;
  wire [4:0]  rde, rdm, rdw;
  wire [1:0]  forwardae, forwardbe;
  wire        memwritee, memreade;
  wire [31:0] aluresulte, storedatae;
  wire [3:0]  wmaske;
  wire [2:0]  funct3e, funct3w;
  wire        mule, dive, mdstall;   // M extension
  wire        validd, misal_e, tgtmis_e, csr_exists_e, csr_ro_e;   // traps
  wire        exc_e, redirect, trap_m, mret_m, commit_m, retire, csr_we, trap_now, mret_now;
  wire [1:0]  tvalsel_e;
  wire [3:0]  causem;

  // CACHE: the data request that should be served in the next cycle is the
  // execute-stage access (it moves to memory stage at the next edge). While
  // frozen nothing moves, so keep asking for the memory-stage access instead.
  assign dreq_we    = freeze ? memwritem  : memwritee;
  assign dreq_re    = freeze ? memreadm   : memreade;
  assign dreq_addr  = freeze ? aluresultm : aluresulte;
  assign dreq_wdata = freeze ? writedatam : storedatae;
  assign dreq_wmask = freeze ? wmaskm     : wmaske;

  controller controller_01 (
    .clk           (clk),
    .reset         (reset),
    .instr         (instrd),
    .validd        (validd),
    .misal_e       (misal_e),
    .tgtmis_e      (tgtmis_e),
    .csr_exists_e  (csr_exists_e),
    .csr_ro_e      (csr_ro_e),
    .exc_e         (exc_e),
    .tvalsel_e     (tvalsel_e),
    .redirect      (redirect),
    .trap_m        (trap_m),
    .mret_m        (mret_m),
    .causem        (causem),
    .commit_m      (commit_m),
    .retire        (retire),
    .csr_we        (csr_we),
    .trap_now      (trap_now),
    .mret_now      (mret_now),
    .eqe           (eqe),
    .lte           (lte),
    .ltue          (ltue),
    .flushe        (flushe),
    .freeze        (freeze),
    .mdstall       (mdstall),
    .mule          (mule),
    .dive          (dive),
    .memwritee     (memwritee),
    .memreade      (memreade),
    .memreadm      (memreadm),
    .resultsrce0   (resultsrce0),
    .resultsrcw    (resultsrcw),
    .memwritem     (memwritem),
    .pcjalsrce     (pcjalsrce),
    .pcsrce        (pcsrce),
    .alusrcae      (alusrcae),
    .alusrcbe      (alusrcbe),
    .regwritem     (regwritem),
    .regwritew     (regwritew),
    .immsrcd        (immsrcd),
    .alucontrole   (alucontrole),
    .funct3e       (funct3e),
    .funct3w       (funct3w)
  );

  hazardunit hazardunit_01 (
    .rs1d        (rs1d),
    .rs2d        (rs2d),
    .rs1e        (rs1e),
    .rs2e        (rs2e),
    .rde         (rde),
    .rdm         (rdm),
    .rdw         (rdw),
    .regwritem   (regwritem),
    .regwritew   (regwritew),
    .resultsrce0 (resultsrce0),
    .pcsrce      (pcsrce),
    .forwardae   (forwardae),
    .forwardbe   (forwardbe),
    .stalld      (stalld),
    .stallf      (stallf),
    .flushd      (flushd),
    .flushe      (flushe)
  );

  datapath #(.HART_ID(HART_ID)) datapath_01 (
    .clk           (clk),
    .reset         (reset),
    .resultsrcw    (resultsrcw),
    .pcjalsrce     (pcjalsrce),
    .pcsrce        (pcsrce),
    .alusrcae      (alusrcae),
    .alusrcbe      (alusrcbe),
    .regwritew     (regwritew),
    .immsrcd       (immsrcd),
    .alucontrole   (alucontrole),
    .funct3e       (funct3e),
    .funct3w       (funct3w),
    .mule          (mule),
    .dive          (dive),
    .mdstall       (mdstall),
    .validd        (validd),
    .misal_e       (misal_e),
    .tgtmis_e      (tgtmis_e),
    .csr_exists_e  (csr_exists_e),
    .csr_ro_e      (csr_ro_e),
    .exc_e         (exc_e),
    .tvalsel_e     (tvalsel_e),
    .redirect      (redirect),
    .trap_m        (trap_m),
    .mret_m        (mret_m),
    .causem        (causem),
    .commit_m      (commit_m),
    .retire        (retire),
    .csr_we        (csr_we),
    .trap_now      (trap_now),
    .mret_now      (mret_now),
    .eqe           (eqe),
    .lte           (lte),
    .ltue          (ltue),
    .pcf           (pcf),
    .instrf        (instrf),
    .instrd        (instrd),
    .aluresultm    (aluresultm),
    .writedatam    (writedatam),
    .wmaskm        (wmaskm),
    .readdatam     (readdatam),
    .forwardae     (forwardae),
    .forwardbe     (forwardbe),
    .rs1d          (rs1d),
    .rs2d          (rs2d),
    .rs1e          (rs1e),
    .rs2e          (rs2e),
    .rde           (rde),
    .rdm           (rdm),
    .rdw           (rdw),
    .stalld        (stalld),
    .stallf        (stallf),
    .flushd        (flushd),
    .flushe        (flushe),
    .freeze        (freeze),
    .imem_addr     (imem_addr),
    .aluresulte    (aluresulte),
    .storedatae    (storedatae),
    .wmaske        (wmaske)
  );

endmodule
