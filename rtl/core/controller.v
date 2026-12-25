module controller #(
  parameter DATA_WIDTH = 32,   // 32 or 64: which instructions are legal
  parameter EN_M = 1,          // multiply and divide
  parameter EN_A = 1,          // atomics
  parameter EN_S = 0           // supervisor mode
) (
  input         clk,
  input         reset,
  input  [31:0] instr,         // decode stage
  input         validd,        // decode holds a fetched instruction (not a bubble)
  input         ifaultd,       // ... fetched from an address with nothing behind it
  input         ipfaultd,      // ... or its fetch had a page fault (cause 12; before cause 1)
  input         eqe,           // branch comparator (execute stage)
  input         lte,
  input         ltue,
  input         flushe,
  input         freeze,        // CACHE, atomics: hold all pipeline registers
  input         mdstall,       // divide busy: hold execute, bubble into memory
  // execute-stage facts from the datapath, for traps
  input         misal_e,       // the load / store address is not aligned to its size
  input         tgtmis_e,      // the branch / jump target is not 4-byte aligned
  input         csr_exists_e,  // the CSR address names a CSR that exists
  input         csr_ro_e,      // ... in the read-only range
  input         csr_ok_e,      // ... and the current mode may use it (csr.v)
  input  [1:0]  priv,          // the mode now: 11 machine, 01 supervisor, 00 user (csr.v)
  input         st_tw,         // mstatus.TW
  input         st_tvm,        // mstatus.TVM
  input         st_tsr,        // mstatus.TSR
  input         daddr_mem,     // the SoC: memory is at the execute stage's data address
  input         daddr_io,      // ... or a device (loads and stores, no atomics); neither:
                               // nothing is there. Read only while execute can move on,
                               // when dreq_addr is that address (riscv_module.v)
  input         irq_valid,     // an enabled interrupt is pending (csr.v)
  input  [3:0]  irq_code,      // ... and its cause
  // address translation of the execute stage's access (dmmu.v, EN_S)
  input         vm_miss,       // it waits for the page-table walker
  input         vm_pfault,     // page fault (cause 13 for a load or lr.w, 15 for the others)
  input         vm_afault,     // access fault found by the translation (cause 5 or 7)
  output        vm_req,        // execute holds a load, store or atomic to translate
  output        vm_store,      // ... that writes
  output        vmstall,       // execute waits for its translation: hold it, bubble into memory
  output        mule,          // M extension: multiply in execute
  output        dive,          // M extension: divide / remainder in execute
  output        resultsrce0,
  output [1:0]  resultsrcw,
  output        memwritee,     // CACHE: store request from execute (none if it traps)
  output        memreade,      // CACHE: load request from execute (none if it traps)
  output        memwritem,
  output        memreadm,      // CACHE: load in memory stage (also lr.w and amo*.w)
  output        pcjalsrce,
  output        pcsrce,
  output        alusrcae,
  output [1:0]  alusrcbe,
  output        regwritem,
  output        regwritew,
  output [2:0]  immsrcd,
  output [3:0]  alucontrole,
  output [2:0]  funct3e,       // branch type / store size in execute
  output [2:0]  funct3w,       // load size and sign in writeback
  output        amom,          // A extension, memory stage (atomic.v): amo*.w
  output        lrm,           // ... lr.w
  output        scm,           // ... sc.w
  output [4:0]  funct5m,       // ... which amo
  output        fencei_now,    // a fence.i commits now: the instruction cache must be emptied
  // traps
  output        exc_e,         // the instruction in execute traps
  output        irq_e,         // ... because an interrupt is taken on it now (rule 4)
  output [2:0]  tvalsel_e,     // its mtval: 000 zero, 001 instruction bits, 010 address,
                               // 011 target, 100 PC
  output        redirect,      // the memory stage commits a trap, mret or CSR write now
  output        trap_m,        // the memory stage holds a trapping instruction
  output        mret_m,        // ... an mret
  output [3:0]  causem,        // the trap cause
  output        intm,          // ... is an interrupt
  output        commit_m,      // ... an instruction that will commit
  output        retire,        // an instruction commits now (instret)
  output        csr_we,        // a CSR write commits now
  output        trap_now,      // a trap is taken now
  output        mret_now,      // an mret or sret is taken now
  output        sret_m,        // ... it is an sret
  output        sfence_now     // an sfence.vma commits now (the TLBs are emptied)
);

  // ---------------- decode ----------------
  wire [6:0] op     = instr[6:0];
  wire [2:0] funct3 = instr[14:12];
  wire [6:0] funct7 = instr[31:25];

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
  wire       valide, validm;  // real instruction, not a bubble
  wire       exce_d;          // decode-stage trap carried into execute
  wire       ifaulte;         // ... an instruction access fault (mtval = PC)
  wire [3:0] causee;
  wire       mrete, csre, csrwre;
  wire       excm, mretm, csrwm;
  wire       memwritee_raw;
  wire       amoe, lre, sce;  // atomics in execute
  wire [4:0] funct5e;
  wire       fenceie, fenceim;  // fence.i in execute, memory stage
  wire       srete, sretm;      // sret (travels with mrete / mretm)
  wire       sfencee, sfencem;  // sfence.vma

  maindec #(.EN_A(EN_A)) md (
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

  aludec #(.DATA_WIDTH(DATA_WIDTH)) ad (
    .opb5       (op[5]),
    .opb3       (op[3]),
    .funct3     (funct3),
    .funct7b5   (instr[30]),
    .funct7b0   (instr[25]),
    .aluop      (aluopd),
    .alucontrol (alucontrold),
    .aluword    (),             // RV64 only: constant 0 at DATA_WIDTH = 32
    .muldiv     (muldivd)
  );

  // Which instructions exist: RV32I, Zicsr, fence / fence.i and the machine-mode
  // system instructions, plus what the parameters add: M, A, supervisor mode, and
  // the 64-bit loads, stores and word operations. Everything else, including any
  // compressed encoding and the all-zero word, is an illegal instruction. csr.v
  // builds misa from the same parameters. Being legal only means "does not trap":
  // riscv_module refuses parameters whose instructions are not built yet.
  localparam OP_SYSTEM = 7'b1110011;
  localparam ECALL  = 32'h0000_0073, EBREAK = 32'h0010_0073,
             MRET   = 32'h3020_0073, WFI    = 32'h1050_0073, SRET = 32'h1020_0073;
  localparam [0:0] RV64  = (DATA_WIDTH == 64);
  localparam [0:0] HAS_M = (EN_M != 0), HAS_A = (EN_A != 0), HAS_S = (EN_S != 0);

  // Immediate shifts of 64-bit registers use bit 25 as a sixth shift-amount bit
  wire [6:0] shift7   = {funct7[6:1], funct7[0] & ~RV64};
  wire       base7    = (funct7 == 7'b0000000);
  wire       alt7     = (funct7 == 7'b0100000);                  // sub, sra
  wire       muldiv7  = (funct7 == 7'b0000001) && HAS_M;
  wire       sfencevma = HAS_S && (op == OP_SYSTEM) && (funct3 == 3'b000) &&
                         (funct7 == 7'b0001001) && (instr[11:7] == 5'd0);
  // Atomics: the operation is in the top five bits; lr has no second operand
  reg amo_op;
  always @(*) begin
    case (instr[31:27])
      5'b00010: amo_op = (instr[24:20] == 5'd0);                                          // lr
      5'b00011, 5'b00001, 5'b00000, 5'b00100, 5'b01100, 5'b01000,                         // sc swap add xor and or
      5'b10000, 5'b10100, 5'b11000, 5'b11100: amo_op = 1'b1;                              // min max minu maxu
      default:  amo_op = 1'b0;
    endcase
  end

  reg legal;
  always @(*) begin
    case (op)
      7'b0000011: legal = (funct3 != 3'b111) && (RV64 || (funct3 != 3'b011 && funct3 != 3'b110)); // loads (ld, lwu: 64)
      7'b0001111: legal = (funct3 == 3'b000) || (funct3 == 3'b001);                       // fence, fence.i
      7'b0010011: legal = (funct3 == 3'b001) ? (shift7 == 7'b0000000) :                   // slli: shamt < DATA_WIDTH
                          (funct3 == 3'b101) ? (shift7 == 7'b0000000 || shift7 == 7'b0100000) : 1'b1;
      7'b0011011: legal = RV64 && ((funct3 == 3'b000) || (funct3 == 3'b001 && base7) ||   // addiw slliw
                                   (funct3 == 3'b101 && (base7 || alt7)));                // srliw sraiw
      7'b0010111, 7'b0110111, 7'b1101111: legal = 1'b1;                                   // auipc, lui, jal
      7'b0100011: legal = (funct3 == 3'b000) || (funct3 == 3'b001) || (funct3 == 3'b010) || // stores
                          (RV64 && funct3 == 3'b011);                                     // sd
      7'b0110011: legal = base7 || muldiv7 ||                                             // ALU, M
                          (alt7 && (funct3 == 3'b000 || funct3 == 3'b101));               // sub, sra
      7'b0111011: legal = RV64 && (((base7 || alt7) && (funct3 == 3'b000 || funct3 == 3'b101)) || // addw subw srlw sraw
                                   (base7 && funct3 == 3'b001) ||                         // sllw
                                   (muldiv7 && (funct3 == 3'b000 || funct3[2])));         // mulw divw divuw remw remuw
      7'b0101111: legal = HAS_A && amo_op && (funct3 == 3'b010 || (RV64 && funct3 == 3'b011)); // atomics
      7'b1100011: legal = (funct3 != 3'b010) && (funct3 != 3'b011);                       // branches
      7'b1100111: legal = (funct3 == 3'b000);                                             // jalr
      OP_SYSTEM:  legal = (funct3 == 3'b000) ? (instr == ECALL || instr == EBREAK ||
                                                instr == MRET  || instr == WFI ||
                                                (HAS_S && instr == SRET) || sfencevma)
                                             : (funct3 != 3'b100);  // CSR: address checked in execute
      default:    legal = 1'b0;
    endcase
  end

  wire ecalld  = (instr == ECALL);
  wire ebreakd = (instr == EBREAK);
  // sret travels as a return like mret, with a flag that picks sepc and the supervisor state
  wire mretd   = validd && (instr == MRET || (HAS_S && instr == SRET));
  wire sretd   = validd && HAS_S && (instr == SRET);
  // An instruction fetched from an address with nothing behind it (instruction access
  // fault, cause 1) is garbage: that goes before everything its bits might say.
  // The mode seen here is the current one: a trap, mret, sret or CSR write that changes it
  // makes the core fetch again, so the instructions behind it are decoded in the new mode.
  // Supervisor mode (EN_S): mret is illegal outside machine mode; sret in user mode, or in
  // supervisor mode while TSR = 1; sfence.vma in user mode, or in supervisor mode while
  // TVM = 1; wfi in user mode, and below machine mode while TW = 1 (as Spike does). ecall
  // has cause 8 (user), 9 (supervisor) or 11 (machine).
  wire in_m    = (priv == 2'b11);
  wire in_s    = (priv == 2'b01);
  wire in_u    = (priv == 2'b00);
  wire privbad = ((instr == MRET) && !in_m) ||
                 (HAS_S && (instr == SRET) && (in_u || (in_s && st_tsr))) ||
                 ((instr == WFI) && ((in_u && HAS_S) || (!in_m && st_tw))) ||
                 (sfencevma && (in_u || (in_s && st_tvm)));
  wire excd    = validd && (ipfaultd || ifaultd || !legal || privbad || ecalld || ebreakd);
  wire [3:0] caused = ipfaultd ? 4'd12 : ifaultd ? 4'd1 : (!legal || privbad) ? 4'd2 : ebreakd ? 4'd3 :
                      in_u ? 4'd8 : in_s ? 4'd9 : 4'd11;
  // CSR instructions: csrrw / csrrwi always write; the others only if rs1 / uimm != 0
  wire csrd    = validd && legal && (op == OP_SYSTEM) && (funct3 != 3'b000);
  wire csrwrd  = csrd && ((funct3[1:0] == 2'b01) || (instr[19:15] != 5'd0));
  // An instruction that traps in decode does nothing else. Of the system
  // instructions only the CSR instructions write a register.
  wire okd     = validd && !excd;
  // Atomics (EN_A): lr.w and sc.w have their own codes, the rest are amo*.w
  wire atomd   = okd && (op == 7'b0101111);
  wire lrd     = atomd && (instr[31:27] == 5'b00010);
  wire scd     = atomd && (instr[31:27] == 5'b00011);
  wire amod    = atomd && !lrd && !scd;
  wire fenceid = okd && (op == 7'b0001111) && (funct3 == 3'b001);
  wire sfenced = okd && sfencevma;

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
    .clear       (flushe | redirect),
    .enable      (redirect | (~freeze & ~mdstall & ~vmstall)),
    .jalrd       (okd && op == 7'b1100111),
    .divd        (okd && divd),
    .validd      (validd),
    .excd        (excd),
    .caused      (caused),
    .ifaultd     (validd && (ifaultd || ipfaultd)),   // mtval = PC
    .mretd       (mretd),
    .csrd        (csrd),
    .csrwrd      (csrwrd),
    .amod        (amod),
    .lrd         (lrd),
    .scd         (scd),
    .funct5d     (instr[31:27]),
    .fenceid     (fenceid),
    .sretd       (sretd),
    .sfenced     (sfenced),
    .funct3d     (funct3),
    .regwrited   (okd && regwrited && (op != OP_SYSTEM || csrd)),
    .memwrited   (okd && memwrited),
    .jumpd       (okd && jumpd),
    .branchd     (okd && branchd),
    .alusrcad    (alusrcad),
    .alusrcbd    (alusrcbd),
    .resultsrcd  (okd ? resultsrcd : 2'b00),
    .alucontrold (alucontrold),
    .regwritee   (regwritee),
    .memwritee   (memwritee_raw),
    .jumpe       (jumpe),
    .branche     (branche),
    .alusrcae    (alusrcae),
    .alusrcbe    (alusrcbe),
    .resultsrce  (resultsrce),
    .alucontrole (alucontrole),
    .jalre       (jalre),
    .dive        (dive),
    .valide      (valide),
    .exce        (exce_d),
    .causee      (causee),
    .ifaulte     (ifaulte),
    .mrete       (mrete),
    .csre        (csre),
    .csrwre      (csrwre),
    .amoe        (amoe),
    .lre         (lre),
    .sce         (sce),
    .funct5e     (funct5e),
    .fenceie     (fenceie),
    .srete       (srete),
    .sfencee     (sfencee),
    .funct3e     (funct3e)
  );

  // ---------------- execute ----------------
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
  assign branchop  = cond ^ funct3e[0];
  assign pcsrce    = (branche & branchop) | jumpe;
  // FIX: select the JALR target (rs1 + imm) when the JALR is in *execute*.
  // The original decoded this from the decode-stage opcode, so JALR jumped to
  // PC + imm unless another JALR happened to be in decode at the same time.
  assign pcjalsrce = jalre;

  // Atomics return their result like a load, so the load-use stall covers them. lr.w and
  // amo*.w also start by reading; sc.w asks for nothing before the memory stage. A
  // misaligned lr.w counts as a load, a misaligned sc.w or amo*.w as a store.
  wire loade   = (resultsrce == 2'b01) & ~sce;
  wire ldmis   = loade & ~amoe & misal_e;                       // cause 4
  wire stmis   = (memwritee_raw | amoe | sce) & misal_e;        // cause 6
  wire jmpmis  = pcsrce & tgtmis_e;                     // cause 0, on the jump itself
  wire csrbad  = csre & (~csr_exists_e | ~csr_ok_e | (csrwre & csr_ro_e));   // cause 2
  // Access faults (TRAP-7): nothing at the address, or an atomic on a device. A load or
  // lr.w gives cause 5, a store, sc.w or amo*.w cause 7, with the address in mtval (an
  // sc.w faults even without a reservation, as on Spike). A misaligned access reports the
  // misalignment instead, as Spike does.
  wire atome   = amoe | lre | sce;
  wire daddrok = daddr_mem | (daddr_io & ~atome);
  // Translation (EN_S): an aligned access that traps for no other reason is translated.
  // While it waits for the walker, daddr_* belong to the walker's address, not to it. A
  // page fault comes before an access fault, as on Spike.
  assign vm_store = memwritee_raw | amoe | sce;
  assign vm_req   = (loade | vm_store) & ~misal_e & ~irq_e;
  assign vmstall  = vm_miss & ~redirect;
  wire ldpf    = vm_pfault & ~vm_store;                                // cause 13
  wire stpf    = vm_pfault & vm_store;                                 // cause 15
  wire pa_ok   = ~vm_miss & ~vm_pfault;                                // the address is physical
  wire ldacc   = loade & ~amoe & ~misal_e & pa_ok & (vm_afault | ~daddrok);   // cause 5
  wire stacc   = vm_store & ~misal_e & pa_ok & (vm_afault | ~daddrok);        // cause 7
  // Rule 4: an interrupt is taken on the instruction in execute. It turns into a trap
  // that has not done anything: its memory request is blocked like any other trap's, so
  // a device is never accessed halfway, and the instruction in the memory stage always
  // finishes. mepc is its PC, so it runs after the return. A divide running here is
  // cancelled (rule 6). Not while the memory stage redirects: then this instruction is
  // dropped anyway, and right after a CSR write or a trap the interrupt state may change.
  assign irq_e = irq_valid & valide & ~redirect;
  assign exc_e = exce_d | ldmis | stmis | ldpf | stpf | ldacc | stacc | jmpmis | csrbad | irq_e;
  // (ldmis, ldpf, stpf, ldacc, stacc and stmis exclude each other; with none of them it is 6, as before)
  wire [3:0] cause_e = irq_e ? irq_code : exce_d ? causee : csrbad ? 4'd2 : jmpmis ? 4'd0 :
                       ldmis ? 4'd4 : ldpf ? 4'd13 : stpf ? 4'd15 : ldacc ? 4'd5 : stacc ? 4'd7 : 4'd6;
  // mtval in the same order as the cause: a decode trap wins over csrbad, which an
  // instruction fetched from nowhere (its bits are garbage) can also raise in user mode
  assign tvalsel_e = irq_e                                    ? 3'b000 :
                     exce_d                               ? ((causee == 4'd2) ? 3'b001 :
                                                             ifaulte ? 3'b100 : 3'b000) :
                     csrbad                              ? 3'b001 :
                     jmpmis                              ? 3'b011 :
                     (ldmis | stmis | ldpf | stpf | ldacc | stacc) ? 3'b010 : 3'b000;

  // Rule 3: a request leaves execute only if this instruction does not trap and
  // nothing older is being committed with a redirect in this very cycle.
  assign memreade  = loade & ~exc_e & ~redirect & ~vmstall;
  assign memwritee = memwritee_raw & ~exc_e & ~redirect & ~vmstall;

  // While a divide runs, execute holds it and the memory stage gets bubbles. A
  // redirect drops whatever is in execute.
  c_iex_im pipreg_e_to_m (
    .clk         (clk),
    .reset       (reset),
    .clear       (mdstall | vmstall | redirect),
    .enable      (~freeze),
    .regwritee   (regwritee & ~exc_e),
    .memwritee   (memwritee_raw & ~exc_e),
    .resultsrce  (exc_e ? 2'b00 : resultsrce),
    .funct3e     (funct3e),
    .valide      (valide),
    .exce        (exc_e),
    .causee      (cause_e),
    .mrete       (mrete & ~exc_e),
    .csrwe       (csrwre & ~exc_e),
    .amoe        (amoe & ~exc_e),
    .lre         (lre & ~exc_e),
    .sce         (sce & ~exc_e),
    .funct5e     (funct5e),
    .fenceie     (fenceie & ~exc_e),
    .srete       (srete & ~exc_e),
    .sfencee     (sfencee & ~exc_e),
    .inte        (irq_e),
    .regwritem   (regwritem),
    .memwritem   (memwritem),
    .resultsrcm  (resultsrcm),
    .funct3m     (funct3m),
    .validm      (validm),
    .excm        (excm),
    .causem      (causem),
    .mretm       (mretm),
    .csrwm       (csrwm),
    .amom        (amom),
    .lrm         (lrm),
    .scm         (scm),
    .funct5m     (funct5m),
    .fenceim     (fenceim),
    .sretm       (sretm),
    .sfencem     (sfencem),
    .intm        (intm)
  );

  // ---------------- memory stage: the commit point ----------------
  // Rule 2: a trap is taken when the faulty instruction is here. Everything older
  // has left; everything younger is dropped. mret, CSR writes and fence.i also
  // redirect: fetching starts again behind them (rule 5), so no later instruction can
  // see the old state. For fence.i the SoC also empties the instruction cache, so the
  // instructions are fetched again from memory, where every store already is (the L1D
  // is write-through). Nothing happens while the pipeline is frozen.
  assign trap_m   = validm & excm;
  assign mret_m   = validm & mretm;
  assign commit_m = validm & ~excm;
  assign redirect = ~freeze & (trap_m | mret_m | (validm & (csrwm | fenceim | sfencem)));
  assign fencei_now = ~freeze & validm & fenceim;
  assign retire   = ~freeze & commit_m;
  assign csr_we   = ~freeze & validm & csrwm;
  assign trap_now = ~freeze & trap_m;
  assign mret_now = ~freeze & mret_m;
  assign sret_m   = sretm;
  assign sfence_now = ~freeze & validm & sfencem;

  c_im_iw pipreg_m_to_w (
    .clk         (clk),
    .reset       (reset),
    .enable      (~freeze),
    .regwritem   (regwritem),
    .resultsrcm  (resultsrcm),
    .funct3m     (funct3m),
    .regwritew   (regwritew),
    .resultsrcw  (resultsrcw),
    .funct3w     (funct3w)
  );

  assign resultsrce0  = resultsrce[0];
  assign mule         = (resultsrce == 2'b11);
  assign memreadm     = (resultsrcm == 2'b01) & ~scm;

endmodule
