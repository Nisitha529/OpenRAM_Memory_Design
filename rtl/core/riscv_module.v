/*
  Name: RISC V RV32IMA
  Description: RV32IMA, Zicsr, machine mode with precise traps
               5 stage pipeline
               Hazard Unit is present for handling both control and data hazards

  M extension (mul mulh mulhsu mulhu div divu rem remu), see muldiv.v:
    multiply  2 cycles (operands registered in execute, multiplied in the
              memory stage); the next instruction waits one cycle if it needs
              the product, as after a load
    divide    33 cycles in execute; the stages behind it hold, the ones ahead
              drain. Divide by zero and -2^31 / -1 give the results the RISC-V
              specification defines (there are no traps)

  A extension (lr.w sc.w amo*.w), see atomic.v: amo*.w reads, computes and writes
  in the memory stage, two cycles more than a load; the pipeline is held
  meanwhile. sc.w takes one extra cycle when it stores.

  User mode (EN_U): mret with mstatus.MPP = 00 enters it; any trap returns to machine mode.
  There, machine CSRs, mret, and wfi while mstatus.TW = 1 are illegal, cycle and instret
  need their mcounteren bit, ecall has cause 8, and machine interrupts are always enabled.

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

  fence.i commits in the memory stage like a CSR write: everything behind it is
  fetched again, and fencei tells the SoC to empty the instruction cache first.

  Interrupts: irq_software, irq_timer and irq_external are mip's MSIP, MTIP and MEIP.
  An interrupt is taken on the instruction in execute (rule 4, see controller.v).

  Access faults (TRAP-7): the SoC knows its address map, the core does not.
    ifault        - instrf was fetched from an address with nothing behind it: the
                    instruction traps with cause 1 (instruction access fault), mtval = PC
    daddr_mem     - memory is at dreq_addr: every access may go there
    daddr_io      - a device is at dreq_addr: loads and stores, but no atomics
    With neither, a load or lr.w traps with cause 5, a store, sc.w or amo*.w with cause
    7 (mtval = the address), and its request never leaves. The core reads daddr_* only
    in cycles when execute can move on, when dreq_addr is the execute stage's address.
    With ifault = 0 and daddr_mem = 1 the core behaves as before.

  CACHE: extra ports for synchronous memories / caches (answer one cycle later).
    freeze        - hold the whole pipeline (a cache has not answered yet)
    imem_addr     - fetch address for the next cycle; instrf must hold its
                    instruction in the next cycle
    dreq_*        - data request for the next cycle; readdatam must hold the
                    load result in the next cycle
    fencei        - a fence.i commits: empty the instruction cache, and start no
                    fetch in this cycle (the next one is for the new path)
  With freeze = 0 and the original combinational imem/dmem (pcf, aluresultm,
  memwritem ports) the core behaves exactly as before.

  Parameters (the defaults give the core for Linux: RV32IMA with user mode; the chip was
  built from an earlier version, without user mode):
    HART_ID       core ID, read as the mhartid CSR
    RESET_PC      address of the first instruction after reset
    MTVEC_RESET   trap handler address until software writes mtvec
    EN_M          multiply and divide; 0 removes the unit, and its instructions
                  are then illegal
    EN_TRACE      1 builds the trace port (trace.v): one record on trace_* for every
                  instruction that finishes or traps. With 0 the ports read zero
    EN_A          atomics; 0 removes them in the same way
    EN_U          user mode (milestone 4): mret, ecall and the CSRs follow the current
                  mode (csr.v, controller.v); 0 leaves only machine mode
    EN_S          supervisor mode: not built yet, must be 0
    DATA_WIDTH    register and address width: must be 32. The trap logic, pipeline
                  registers, register file, muxes and immediates follow it. A
                  64-bit core also needs a 64-bit muldiv, atomic, load_extend
                  and store_align, the word operations (addw ...) in the ALU path,
                  and 64-bit caches.
  EN_* set both misa (csr.v) and the list of legal instructions (controller.v).
*/

module riscv_module #(
  parameter DATA_WIDTH = 32,
  parameter [DATA_WIDTH-1:0] HART_ID     = {DATA_WIDTH{1'b0}},
  parameter [DATA_WIDTH-1:0] RESET_PC    = {DATA_WIDTH{1'b0}},
  parameter [DATA_WIDTH-1:0] MTVEC_RESET = {DATA_WIDTH{1'b0}},
  parameter EN_M = 1,
  parameter EN_A = 1,
  parameter EN_S = 0,
  parameter EN_U = 1,
  parameter EN_TRACE = 0
) (
  input  clk,
  input  reset,
  output [DATA_WIDTH-1:0] pcf,
  input  [31:0] instrf,
  output        memwritem,
  output [DATA_WIDTH-1:0] aluresultm,
  output [DATA_WIDTH-1:0] writedatam,
  output [DATA_WIDTH/8-1:0] wmaskm,
  input  [DATA_WIDTH-1:0] readdatam,
  // CACHE ports
  input         freeze,
  output [DATA_WIDTH-1:0] imem_addr,
  output        memreadm,
  output        dreq_we,
  output        dreq_re,
  output [DATA_WIDTH-1:0] dreq_addr,
  output [DATA_WIDTH-1:0] dreq_wdata,
  output [DATA_WIDTH/8-1:0] dreq_wmask,
  output        fencei,
  // interrupt inputs, from flip-flops in the SoC
  input         irq_software,
  input         irq_timer,
  input         irq_external,
  // what the SoC's address map says (access faults)
  input         ifault,
  input         daddr_mem,
  input         daddr_io,
  // trace port (trace.v); all zero without EN_TRACE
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

  // Parameter values the core cannot honour stop the build. Verilog-2005 has no
  // $error for this, so each check asks for a module that does not exist: every
  // tool then stops and prints its name.
  generate
  if (DATA_WIDTH != 32) begin : g_check_width
    ERROR_riscv_module_DATA_WIDTH_must_be_32 stop ();
  end
  if (EN_S != 0) begin : g_check_s
    ERROR_riscv_module_EN_S_supervisor_mode_is_not_built_yet stop ();
  end
  if (RESET_PC[1:0] != 2'b00) begin : g_check_reset_pc
    ERROR_riscv_module_RESET_PC_must_be_a_multiple_of_4 stop ();
  end
  if (MTVEC_RESET[1:0] != 2'b00) begin : g_check_mtvec
    ERROR_riscv_module_MTVEC_RESET_must_be_a_multiple_of_4 stop ();
  end
  endgenerate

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
  wire [DATA_WIDTH-1:0] aluresulte, storedatae;
  wire [DATA_WIDTH/8-1:0] wmaske;
  wire [2:0]  funct3e, funct3w;
  wire        mule, dive, mdstall;   // M extension
  wire        validd, misal_e, tgtmis_e, csr_exists_e, csr_ro_e;   // traps
  wire        csr_ok_e, priv_u, st_tw;                             // user mode
  wire        exc_e, redirect, trap_m, mret_m, commit_m, retire, csr_we, trap_now, mret_now;
  wire [2:0]  tvalsel_e;
  wire        ifaultd;
  wire [3:0]  causem;
  wire        intm, irq_e, irq_valid;   // interrupts
  wire [3:0]  irq_code;

  // A extension. core_* are the memory stage's own signals; atomic.v turns them into
  // what the memory sees, and holds the core while an atomic needs another step.
  wire        amom, lrm, scm;
  wire [4:0]  funct5m;
  wire        core_memreadm, core_memwritem;
  wire [DATA_WIDTH-1:0] core_writedatam, core_readdatam;
  wire        atomic_busy, atomic_store;
  wire        hold = freeze | atomic_busy;
  generate
  if (EN_A != 0) begin : g_atomic
    atomic #(.DATA_WIDTH(DATA_WIDTH)) u_atomic (
      .clk         (clk),
      .reset       (reset),
      .freeze      (freeze),
      .trap        (trap_now),
      .amom        (amom),
      .lrm         (lrm),
      .scm         (scm),
      .funct5m     (funct5m),
      .readm       (core_memreadm),
      .writem      (core_memwritem),
      .addrm       (aluresultm),
      .storem      (core_writedatam),
      .resultm     (core_readdatam),
      .busy        (atomic_busy),
      .readdatam   (readdatam),
      .memreadm    (memreadm),
      .memwritem   (memwritem),
      .writedatam  (writedatam),
      .store_next  (atomic_store)
    );
  end else begin : g_no_atomic
    // the decoder reports these instructions as illegal, so the flags stay 0
    wire unused_bits = &{1'b0, amom, lrm, scm, funct5m};
    assign memreadm       = core_memreadm;
    assign memwritem      = core_memwritem;
    assign writedatam     = core_writedatam;
    assign core_readdatam = readdatam;
    assign atomic_busy    = 1'b0;
    assign atomic_store   = 1'b0;
  end
  endgenerate

  // CACHE: the data request that should be served in the next cycle is the
  // execute-stage access (it moves to memory stage at the next edge). While
  // frozen nothing moves, so keep asking for the memory-stage access instead.
  // An atomic that needs another step asks for its store, or for nothing.
  assign dreq_we    = freeze ? memwritem  : atomic_busy ? atomic_store : memwritee;
  assign dreq_re    = freeze ? memreadm   : atomic_busy ? 1'b0         : memreade;
  assign dreq_addr  = hold   ? aluresultm : aluresulte;
  assign dreq_wdata = hold   ? writedatam : storedatae;
  assign dreq_wmask = hold   ? wmaskm     : wmaske;

  controller #(
    .DATA_WIDTH    (DATA_WIDTH),
    .EN_M          (EN_M),
    .EN_A          (EN_A),
    .EN_S          (EN_S)
  ) controller_01 (
    .clk           (clk),
    .reset         (reset),
    .instr         (instrd),
    .validd        (validd),
    .ifaultd       (ifaultd),
    .daddr_mem     (daddr_mem),
    .daddr_io      (daddr_io),
    .misal_e       (misal_e),
    .tgtmis_e      (tgtmis_e),
    .csr_exists_e  (csr_exists_e),
    .csr_ro_e      (csr_ro_e),
    .csr_ok_e      (csr_ok_e),
    .priv_u        (priv_u),
    .st_tw         (st_tw),
    .irq_valid     (irq_valid),
    .irq_code      (irq_code),
    .irq_e         (irq_e),
    .intm          (intm),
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
    .freeze        (hold),
    .mdstall       (mdstall),
    .mule          (mule),
    .dive          (dive),
    .memwritee     (memwritee),
    .memreade      (memreade),
    .memreadm      (core_memreadm),
    .resultsrce0   (resultsrce0),
    .resultsrcw    (resultsrcw),
    .memwritem     (core_memwritem),
    .pcjalsrce     (pcjalsrce),
    .pcsrce        (pcsrce),
    .alusrcae      (alusrcae),
    .alusrcbe      (alusrcbe),
    .regwritem     (regwritem),
    .regwritew     (regwritew),
    .immsrcd        (immsrcd),
    .alucontrole   (alucontrole),
    .funct3e       (funct3e),
    .funct3w       (funct3w),
    .amom          (amom),
    .lrm           (lrm),
    .scm           (scm),
    .funct5m       (funct5m),
    .fencei_now    (fencei)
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

  datapath #(
    .DATA_WIDTH    (DATA_WIDTH),
    .HART_ID       (HART_ID),
    .RESET_PC      (RESET_PC),
    .MTVEC_RESET   (MTVEC_RESET),
    .EN_M          (EN_M),
    .EN_A          (EN_A),
    .EN_S          (EN_S),
    .EN_U          (EN_U),
    .EN_TRACE      (EN_TRACE)
  ) datapath_01 (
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
    .ifaultd       (ifaultd),
    .misal_e       (misal_e),
    .tgtmis_e      (tgtmis_e),
    .csr_exists_e  (csr_exists_e),
    .csr_ro_e      (csr_ro_e),
    .csr_ok_e      (csr_ok_e),
    .priv_u        (priv_u),
    .st_tw         (st_tw),
    .irq_valid     (irq_valid),
    .irq_code      (irq_code),
    .irq_e         (irq_e),
    .intm          (intm),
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
    .ifault        (ifault),
    .irq_software  (irq_software),
    .irq_timer     (irq_timer),
    .irq_external  (irq_external),
    .instrd        (instrd),
    .aluresultm    (aluresultm),
    .writedatam    (core_writedatam),
    .wmaskm        (wmaskm),
    .readdatam     (core_readdatam),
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
    .freeze        (hold),
    .imem_addr     (imem_addr),
    .aluresulte    (aluresulte),
    .storedatae    (storedatae),
    .wmaske        (wmaske),
    .memreadm      (core_memreadm),
    .memwritem     (memwritem),
    .storedatam    (writedatam),
    .trace_valid    (trace_valid),
    .trace_pc       (trace_pc),
    .trace_insn     (trace_insn),
    .trace_trap     (trace_trap),
    .trace_interrupt (trace_interrupt),
    .trace_cause    (trace_cause),
    .trace_tval     (trace_tval),
    .trace_rd       (trace_rd),
    .trace_rd_data  (trace_rd_data),
    .trace_load     (trace_load),
    .trace_store    (trace_store),
    .trace_addr     (trace_addr),
    .trace_mask     (trace_mask),
    .trace_store_data (trace_store_data)
  );

endmodule
