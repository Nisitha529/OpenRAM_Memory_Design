// Control and status registers (CSRs), the privilege mode and the trap state.
//
// Read (execute stage). A CSR instruction reads in execute: the controller makes
// the ALU compute 0 + rdata (alusrca = 1, alusrcb = 11), so the old value takes the
// ordinary ALU result path. exists, readonly and allowed let the controller raise an
// illegal-instruction trap for a CSR that is not here, a write to a read-only one
// (address bits 11:10 = 11), or a CSR the current mode may not use.
//
// Write, trap, mret and sret (memory stage). All of them happen at the commit point:
// the controller qualifies we, trap, mret and sret with "no freeze", and makes the
// pipeline fetch again behind every CSR write, mret and sret, so a later instruction
// never reads a stale value.
//
//   address   name                 contents
//   0x300     mstatus              MIE (3), MPIE (7), MPP (12:11); with user mode (EN_U) also
//                                  MPRV (17) and TW (21); with supervisor mode (EN_S) also SIE
//                                  (1), SPIE (5), SPP (8), FS (14:13, stored only: there is no
//                                  FPU, but Spike keeps them too), SUM (18), MXR (19), TVM (20),
//                                  TSR (22), and SD (31) = FS is 11. MPP holds only modes that
//                                  exist; 10, or 01 without supervisor mode, give 00 (as Spike)
//   0x301     misa                 register width (top two bits) and extensions, from the
//                                  parameters (RV32IMASU = 0x40141101); writes are ignored
//   0x310     mstatush             EN_S, 32-bit: reads 0, writes are ignored (no big-endian, no
//                                  hypervisor). OpenSBI uses it in every trap on RV32
//   0x302     medeleg              EN_S: exceptions handed to supervisor mode (causes 0-9, 12,
//                                  13, 15, and 19 as on Spike)
//   0x303     mideleg              EN_S: interrupts handed to supervisor mode (1, 5, 9)
//   0x304     mie                  MSIE (3), MTIE (7), MEIE (11); EN_S also SSIE (1), STIE (5), SEIE (9)
//   0x305     mtvec                trap handler address (4-byte aligned); EN_S: bit 0 = 1 is
//                                  vectored mode, where an interrupt goes to base + 4 x cause
//   0x306     mcounteren           EN_U: CY (0), TM (1), IR (2) let lower modes read the counters
//   0x340     mscratch             free for the trap handler
//   0x341     mepc                 address of the instruction that trapped
//   0x342     mcause               trap cause (top bit: interrupt)
//   0x343     mtval                faulting address, or the illegal instruction's bits
//   0x344     mip                  pending interrupts: MSIP (3), MTIP (7), MEIP (11) straight from
//                                  the inputs; EN_S also SSIP (1), STIP (5), SEIP (9), written by
//                                  machine mode (PRIV-4); SEIP also comes from the PLIC's
//                                  supervisor context
//   0x100     sstatus              EN_S: mstatus's SIE, SPIE, SPP, FS, SUM, MXR, SD
//   0x104     sie, 0x144 sip       EN_S: mie and mip, only the bits in mideleg; sip writes SSIP
//   0x105     stvec                EN_S: supervisor trap handler (direct or vectored, as mtvec)
//   0x106     scounteren           EN_S: CY, TM, IR for user mode, on top of mcounteren
//   0x140-143 sscratch, sepc, scause, stval   EN_S: as the machine ones
//   0x180     satp                 EN_S: MODE (31) and the page table's physical page (21:0);
//                                  address-space IDs read 0 (VM-1)
//   0xB00     mcycle,   0xC00 cycle     clock cycles, low word (cycle: read-only)
//   0xB80     mcycleh,  0xC80 cycleh    high word (32-bit registers only)
//   0xB02     minstret, 0xC02 instret   instructions committed, low word
//   0xB82     minstreth,0xC82 instreth  high word (32-bit registers only)
//   0xF11-F13 mvendorid, marchid, mimpid   0
//   0xF14     mhartid              HART_ID (parameter)
//   0xF15     mconfigptr           0
//   anything else: not here (illegal instruction)
//
// instret counts an instruction when it commits: when it leaves the memory stage
// without a trap. A trapping instruction is not counted, and neither are bubbles.
// A read includes the instruction in the memory stage, which commits in the same
// cycle as the reader moves on, so the value read is exactly the number of
// instructions before the reader. A write to minstret or minstreth replaces the
// writing instruction's own increment, as the RISC-V specification requires.
//
// Privilege (EN_U, EN_S): machine (11), supervisor (01) or user (00) mode. A trap goes to
// machine mode, unless it comes from supervisor or user mode and its bit is set in medeleg
// (exceptions) or mideleg (interrupts): then it goes to supervisor mode (sepc, scause,
// stval, SPP, SPIE, stvec), and tvec says where. mret returns to the mode in MPP and sets MPP
// to the least privileged mode; sret returns to the mode in SPP and sets SPP to user. A return
// to a mode below machine clears MPRV. allowed is 0 for a CSR above the current mode, for
// satp in supervisor mode while TVM = 1, and for a counter whose enable bit is 0
// (mcounteren for supervisor mode, mcounteren and scounteren for user mode). MPRV, SUM, MXR
// and satp go to the address translation (milestone 5).
//
// Interrupts (TRAP-6): irq_valid says that an interrupt is to be taken now, irq_code which.
// A pending, enabled interrupt that is not delegated is taken unless the core is in machine
// mode with MIE = 0; a delegated one is taken in user mode, or in supervisor mode with SIE,
// never in machine mode. Machine-level ones go first; within a level the order is external,
// software, timer (11, 3, 7, 9, 1, 5). Both outputs come from flip-flops, so they follow a
// change one cycle late. That is early enough: an instruction that changes the interrupt
// state makes the core fetch again, so the next instruction reaches the execute stage, where
// the interrupt is taken, at least two cycles later.
//
// DATA_WIDTH is 32 or 64. With 64-bit registers one read returns a whole counter,
// so the high words do not exist there. CSR addresses (12 bits), the cause code
// and the counters (64 bits) have the same size at both widths. Supervisor mode and satp
// follow the 32-bit layout (Sv32) only.
// EN_* say which extensions misa reports; the controller gets the same parameters
// for its list of legal instructions, so the two always agree.
module csr #(
  parameter DATA_WIDTH = 32,
  parameter [DATA_WIDTH-1:0] HART_ID     = {DATA_WIDTH{1'b0}},
  parameter [DATA_WIDTH-1:0] MTVEC_RESET = {DATA_WIDTH{1'b0}},  // mtvec until software writes it
  parameter EN_M = 1,             // multiply and divide
  parameter EN_A = 1,             // atomics
  parameter EN_S = 0,             // supervisor mode
  parameter EN_U = 0              // user mode
) (
  input             clk,
  input             reset,
  // read, execute stage
  input      [11:0] raddr,
  output reg [DATA_WIDTH-1:0] rdata,
  output     [DATA_WIDTH-1:0] rdata_rmw,  // the value csrrs / csrrc modify (see mip below)
  output reg        exists,       // raddr names a CSR that is implemented here
  output            readonly,     // raddr is in the read-only range
  input             commit_m,     // the instruction in the memory stage will commit
  // commit, memory stage: one cycle only, already qualified with "no freeze"
  input             retire,       // an instruction commits now: instret + 1
  input             we,           // a CSR instruction commits now: write waddr
  input      [11:0] waddr,
  input      [DATA_WIDTH-1:0] wdata,
  input             trap,         // take a trap now
  input      [3:0]  cause,
  input      [DATA_WIDTH-1:0] epc,
  input      [DATA_WIDTH-1:0] tval,
  input             mret,         // return from a machine trap now
  input             sret,         // return from a supervisor trap now
  input             intr,         // the trap taken now is an interrupt
  input             irq_software, // MSIP, from the CLINT
  input             irq_timer,    // MTIP, from the CLINT
  input             irq_external, // MEIP, from the interrupt controller (context 0)
  input             irq_s_external, // SEIP, from the interrupt controller (context 1)
  output reg        irq_valid,    // an interrupt is to be taken now
  output reg [3:0]  irq_code,     // ... its cause
  output     [1:0]  priv,         // the mode now: 11 machine, 01 supervisor, 00 user
  output            tw,           // mstatus.TW
  output            tvm,          // mstatus.TVM
  output            tsr,          // mstatus.TSR
  output            allowed,      // the current mode may use the CSR at raddr
  output     [DATA_WIDTH-1:0] mtvec,
  output     [DATA_WIDTH-1:0] tvec,   // where the trap taken now goes (mtvec or stvec)
  output     [DATA_WIDTH-1:0] mepc,
  output     [DATA_WIDTH-1:0] sepc,
  // for the address translation (milestone 5)
  output     [DATA_WIDTH-1:0] satp,
  output            mprv,
  output     [1:0]  mpp,
  output            sum,
  output            mxr,
  output            satp_wr,      // a satp write commits now: the TLBs must be emptied
  input      [63:0] mtime         // the CLINT's mtime: time and timeh read it (EN_S)
);

  localparam [0:0] RV32 = (DATA_WIDTH == 32);
  localparam [0:0] HAS_M = (EN_M != 0), HAS_A = (EN_A != 0),
                   HAS_S = (EN_S != 0), HAS_U = (EN_U != 0);
  localparam [1:0] PRV_U = 2'b00, PRV_S = 2'b01, PRV_M = 2'b11;
  localparam [1:0] LEAST = HAS_U ? PRV_U : PRV_M;       // the least privileged mode
  // misa: one bit per letter of the alphabet, and the width: 1 = 32 bits, 2 = 64
  localparam [25:0] MISA_EXT = {5'd0, HAS_U, 1'b0, HAS_S, 5'd0, HAS_M, 3'd0, 1'b1 /* I */, 7'd0, HAS_A};
  localparam [1:0]  MISA_MXL = RV32 ? 2'd1 : 2'd2;
  localparam [19:0] MEDELEG_MASK = 20'h8B3FF;           // causes 0-9, 12, 13, 15, 19
  localparam [11:0] SINT_MASK    = 12'h222;             // SSIP, STIP, SEIP

  // ---------------- state ----------------
  reg  [1:0] priv_q;
  reg        st_mie, st_mpie, st_sie, st_spie, st_spp;
  reg  [1:0] st_mpp, st_fs;
  reg        st_mprv, st_tw, st_sum, st_mxr, st_tvm, st_tsr;
  reg  [2:0] mcen, scen;                                // mcounteren, scounteren: CY, TM, IR
  reg  [11:0] ie;                                       // mie
  reg        sw_ssip, sw_stip, sw_seip;                 // mip bits machine mode writes
  reg  [19:0] medeleg_q;
  reg  [11:0] mideleg_q;
  reg [DATA_WIDTH-1:2] tvec_q, stvec_q;
  reg        tvec_vec, stvec_vec;                       // vectored mode (EN_S)
  reg [DATA_WIDTH-1:0] scratch_q, sscratch_q;
  reg [DATA_WIDTH-1:2] epc_q, sepc_q;
  reg        cause_int, scause_int;
  reg [3:0]  cause_q, scause_q;
  reg [DATA_WIDTH-1:0] tval_q, stval_q;
  reg        satp_mode;
  reg [21:0] satp_ppn;
  reg [63:0] cycle_q;
  reg [63:0] instret_q;

  wire [11:0] ip = {irq_external, 1'b0, sw_seip | (HAS_S & irq_s_external), 1'b0,
                    irq_timer, 1'b0, sw_stip, 1'b0, irq_software, 1'b0, sw_ssip, 1'b0};
  wire        sd = (st_fs == 2'b11);
  wire [DATA_WIDTH-1:0] mstatus_v = {sd, {(DATA_WIDTH-24){1'b0}}, st_tsr, st_tw, st_tvm, st_mxr,
                                     st_sum, st_mprv, 2'b00, st_fs, st_mpp, 2'b00, st_spp,
                                     st_mpie, 1'b0, st_spie, 1'b0, st_mie, 1'b0, st_sie, 1'b0};
  wire [DATA_WIDTH-1:0] sstatus_v = {sd, {(DATA_WIDTH-24){1'b0}}, 3'd0, st_mxr, st_sum,
                                     3'd0, st_fs, 4'd0, st_spp, 2'b00, st_spie, 3'd0, st_sie, 1'b0};

  assign priv     = priv_q;
  assign tw       = st_tw;
  assign tvm      = st_tvm;
  assign tsr      = st_tsr;
  assign mtvec    = {tvec_q, 1'b0, tvec_vec};
  assign mepc     = {epc_q, 2'b00};
  assign sepc     = {sepc_q, 2'b00};
  assign satp     = {satp_mode, {(DATA_WIDTH-23){1'b0}}, satp_ppn};
  assign mprv     = st_mprv;
  assign mpp      = st_mpp;
  assign sum      = st_sum;
  assign mxr      = st_mxr;
  assign satp_wr  = HAS_S & we & (waddr == 12'h180);
  // mip.SEIP reads as the software bit OR the PLIC's signal, but csrrs and csrrc modify the
  // software bit alone (as the specification says): otherwise a csrs / csrc on mip while the PLIC
  // asserts would copy its signal into the software bit, where it would stay for ever
  assign rdata_rmw = (raddr == 12'h344) ? {rdata[DATA_WIDTH-1:10], sw_seip, rdata[8:0]} : rdata;
  assign readonly = (raddr[11:10] == 2'b11);

  // ---------------- who may use a CSR ----------------
  wire [1:0] lvl     = raddr[9:8];                      // the lowest mode that may use it
  wire       lvl_ok  = (priv_q >= lvl) && (lvl != 2'b10);
  wire       is_cnt  = (raddr[11:8] == 4'hC) && (raddr[6:2] == 5'd0);  // cycle, time, instret (+h)
  wire [1:0] cbit    = raddr[1:0];                      // 0 CY, 1 TM, 2 IR
  // cycle and instret; time with supervisor mode only (it reads the CLINT's mtime)
  wire       here    = (cbit == 2'd0) || (cbit == 2'd2) || (cbit == 2'd1 && HAS_S);
  wire       cnt_ok  = (priv_q == PRV_M) ||
                       (here && priv_q == PRV_S && mcen[cbit]) ||
                       (here && priv_q == PRV_U && mcen[cbit] && (scen[cbit] || !HAS_S));
  wire       satp_ok = !(raddr == 12'h180 && priv_q == PRV_S && st_tvm);
  assign allowed = lvl_ok && (!is_cnt || cnt_ok) && satp_ok;

  // ---------------- where a trap goes ----------------
  wire [19:0] cause_bit = 20'd1 << cause;
  wire        deleg = HAS_S && (priv_q != PRV_M) &&
                      (intr ? |(mideleg_q & cause_bit[11:0]) : |(medeleg_q & cause_bit));
  // Vectored mode: an interrupt goes to base + 4 x cause, an exception to base (as Spike)
  wire [DATA_WIDTH-1:2] tbase = deleg ? stvec_q : tvec_q;
  wire                  tvecd = deleg ? stvec_vec : tvec_vec;
  wire [DATA_WIDTH-1:2] toff  = {{(DATA_WIDTH-6){1'b0}}, (tvecd && intr) ? cause : 4'd0};
  assign tvec = {tbase + toff, 2'b00};

  wire [63:0] instret_now = instret_q + {63'd0, commit_m};

  // epc and mepc are 4-byte aligned: there are no compressed instructions
  wire unused_bits = &{1'b0, epc[1:0], HAS_A};

  // ---------------- read ----------------
  always @(*) begin
    exists = 1'b1;
    rdata  = {DATA_WIDTH{1'b0}};
    case (raddr)
      12'h300: rdata = mstatus_v;
      12'h301: rdata = {MISA_MXL, {(DATA_WIDTH-28){1'b0}}, MISA_EXT};
      12'h310: exists = HAS_S && RV32;      // mstatush: 0 (little-endian, no hypervisor)
      12'h302: begin rdata[19:0] = medeleg_q; exists = HAS_S; end
      12'h303: begin rdata[11:0] = mideleg_q; exists = HAS_S; end
      12'h304: rdata[11:0] = ie;
      12'h305: rdata = mtvec;
      12'h306: begin rdata[2:0] = mcen; exists = HAS_U; end
      12'h340: rdata = scratch_q;
      12'h341: rdata = mepc;
      12'h342: rdata = {cause_int, {(DATA_WIDTH-5){1'b0}}, cause_q};
      12'h343: rdata = tval_q;
      12'h344: rdata[11:0] = ip;
      12'h100: begin rdata = sstatus_v; exists = HAS_S; end
      12'h104: begin rdata[11:0] = ie & mideleg_q; exists = HAS_S; end
      12'h105: begin rdata = {stvec_q, 1'b0, stvec_vec}; exists = HAS_S; end
      12'h106: begin rdata[2:0] = scen; exists = HAS_S; end
      12'h140: begin rdata = sscratch_q; exists = HAS_S; end
      12'h141: begin rdata = sepc; exists = HAS_S; end
      12'h142: begin rdata = {scause_int, {(DATA_WIDTH-5){1'b0}}, scause_q}; exists = HAS_S; end
      12'h143: begin rdata = stval_q; exists = HAS_S; end
      12'h144: begin rdata[11:0] = ip & mideleg_q; exists = HAS_S; end
      12'h180: begin rdata = satp; exists = HAS_S; end
      12'hB00, 12'hC00: rdata = cycle_q[DATA_WIDTH-1:0];
      12'hB80, 12'hC80: begin
        rdata  = {{(DATA_WIDTH-32){1'b0}}, cycle_q[63:32]};
        exists = RV32;
      end
      12'hC01: begin rdata = mtime[DATA_WIDTH-1:0]; exists = HAS_S; end
      12'hC81: begin
        rdata  = {{(DATA_WIDTH-32){1'b0}}, mtime[63:32]};
        exists = HAS_S && RV32;
      end
      12'hB02, 12'hC02: rdata = instret_now[DATA_WIDTH-1:0];
      12'hB82, 12'hC82: begin
        rdata  = {{(DATA_WIDTH-32){1'b0}}, instret_now[63:32]};
        exists = RV32;
      end
      12'hF11, 12'hF12, 12'hF13, 12'hF15: rdata = {DATA_WIDTH{1'b0}};
      12'hF14: rdata = HART_ID;
      default: exists = 1'b0;
    endcase
  end

  // the interrupt to take, if any (see the header)
  wire [11:0] pend   = ip & ie;
  wire [11:0] m_pend = pend & ~mideleg_q;
  wire [11:0] s_pend = pend & mideleg_q;
  wire        m_on   = (priv_q != PRV_M) || st_mie;
  wire        s_on   = (priv_q == PRV_U) || (priv_q == PRV_S && st_sie);
  wire        m_go   = m_on && (m_pend != 12'd0);
  wire        s_go   = s_on && (s_pend != 12'd0);
  // irq_code only matters while irq_valid = 1; otherwise it follows m_pend, so that without
  // supervisor mode this is exactly the machine-only logic of before (default 7)
  wire [11:0] take   = m_go ? m_pend : s_go ? s_pend : m_pend;
  wire [3:0]  take_code = take[11] ? 4'd11 : take[3] ? 4'd3 : take[7] ? 4'd7 :
                          take[9]  ? 4'd9  : take[1] ? 4'd1 : take[5] ? 4'd5 : 4'd7;
  wire        unused_take = &{1'b0, take[10], take[8], take[6], take[4], take[2], take[0]};

  // a write to MPP keeps only modes that exist
  function [1:0] legal_mode(input [1:0] m);
    legal_mode = (m == PRV_M) ? PRV_M : (m == PRV_S && HAS_S) ? PRV_S : LEAST;
  endfunction

  // ---------------- write, trap, mret, sret ----------------
  always @(posedge clk or posedge reset) begin
    if (reset) begin
      priv_q    <= PRV_M;
      st_mie    <= 1'b0;  st_mpie <= 1'b0;  st_sie <= 1'b0;  st_spie <= 1'b0;  st_spp <= 1'b0;
      st_mpp    <= PRV_M; st_fs   <= 2'b00;
      st_mprv   <= 1'b0;  st_tw   <= 1'b0;  st_sum <= 1'b0;  st_mxr  <= 1'b0;
      st_tvm    <= 1'b0;  st_tsr  <= 1'b0;
      mcen      <= 3'd0;  scen    <= 3'd0;
      ie        <= 12'd0;
      sw_ssip   <= 1'b0;  sw_stip <= 1'b0;  sw_seip <= 1'b0;
      medeleg_q <= 20'd0; mideleg_q <= 12'd0;
      tvec_q    <= MTVEC_RESET[DATA_WIDTH-1:2];
      stvec_q   <= {(DATA_WIDTH-2){1'b0}};
      tvec_vec  <= HAS_S & MTVEC_RESET[0];  stvec_vec <= 1'b0;
      scratch_q <= {DATA_WIDTH{1'b0}};
      sscratch_q <= {DATA_WIDTH{1'b0}};
      epc_q     <= {(DATA_WIDTH-2){1'b0}};
      sepc_q    <= {(DATA_WIDTH-2){1'b0}};
      cause_int <= 1'b0;  cause_q  <= 4'd0;
      scause_int <= 1'b0; scause_q <= 4'd0;
      tval_q    <= {DATA_WIDTH{1'b0}};
      stval_q   <= {DATA_WIDTH{1'b0}};
      satp_mode <= 1'b0;  satp_ppn <= 22'd0;
      irq_valid <= 1'b0;
      irq_code  <= 4'd0;
      cycle_q   <= 64'd0;
      instret_q <= 64'd0;
    end else begin
      // counters: a write replaces the count for that cycle
      if (we && waddr == 12'hB00)              cycle_q[DATA_WIDTH-1:0] <= wdata;
      else if (we && waddr == 12'hB80 && RV32) cycle_q[63:32]          <= wdata[31:0];
      else                                     cycle_q                 <= cycle_q + 64'd1;

      if (we && waddr == 12'hB02)              instret_q[DATA_WIDTH-1:0] <= wdata;
      else if (we && waddr == 12'hB82 && RV32) instret_q[63:32]          <= wdata[31:0];
      else if (retire)                         instret_q                 <= instret_q + 64'd1;

      if (we) begin
        case (waddr)
          12'h300: begin
            st_mie  <= wdata[3];
            st_mpie <= wdata[7];
            st_mpp  <= legal_mode(wdata[12:11]);
            if (HAS_U) begin
              st_mprv <= wdata[17];
              st_tw   <= wdata[21];
            end
            if (HAS_S) begin
              st_sie  <= wdata[1];
              st_spie <= wdata[5];
              st_spp  <= wdata[8];
              st_fs   <= wdata[14:13];
              st_sum  <= wdata[18];
              st_mxr  <= wdata[19];
              st_tvm  <= wdata[20];
              st_tsr  <= wdata[22];
            end
          end
          12'h100: if (HAS_S) begin
            st_sie  <= wdata[1];
            st_spie <= wdata[5];
            st_spp  <= wdata[8];
            st_fs   <= wdata[14:13];
            st_sum  <= wdata[18];
            st_mxr  <= wdata[19];
          end
          12'h302: if (HAS_S) medeleg_q <= wdata[19:0] & MEDELEG_MASK;
          12'h303: if (HAS_S) mideleg_q <= wdata[11:0] & SINT_MASK;
          12'h304: ie <= wdata[11:0] & (HAS_S ? 12'hAAA : 12'h888);
          12'h305: begin tvec_q <= wdata[DATA_WIDTH-1:2]; tvec_vec <= HAS_S & wdata[0]; end
          12'h306: if (HAS_U) mcen <= wdata[2:0];
          12'h340: scratch_q <= wdata;
          12'h341: epc_q     <= wdata[DATA_WIDTH-1:2];
          12'h342: begin cause_int <= wdata[DATA_WIDTH-1]; cause_q <= wdata[3:0]; end
          12'h343: tval_q    <= wdata;
          12'h344: if (HAS_S) begin
            sw_ssip <= wdata[1];
            sw_stip <= wdata[5];
            sw_seip <= wdata[9];
          end
          12'h104: if (HAS_S) ie <= (ie & ~mideleg_q) | (wdata[11:0] & mideleg_q);
          12'h105: if (HAS_S) begin stvec_q <= wdata[DATA_WIDTH-1:2]; stvec_vec <= wdata[0]; end
          12'h106: if (HAS_S) scen <= wdata[2:0];
          12'h140: if (HAS_S) sscratch_q <= wdata;
          12'h141: if (HAS_S) sepc_q <= wdata[DATA_WIDTH-1:2];
          12'h142: if (HAS_S) begin scause_int <= wdata[DATA_WIDTH-1]; scause_q <= wdata[3:0]; end
          12'h143: if (HAS_S) stval_q <= wdata;
          12'h144: if (HAS_S && mideleg_q[1]) sw_ssip <= wdata[1];
          12'h180: if (HAS_S) begin satp_mode <= wdata[DATA_WIDTH-1]; satp_ppn <= wdata[21:0]; end
          default: ;                    // misa and the counters: see above
        endcase
      end

      irq_valid <= m_go | s_go;
      irq_code  <= take_code;

      if (trap && deleg) begin
        sepc_q     <= epc[DATA_WIDTH-1:2];
        scause_int <= intr;
        scause_q   <= cause;
        stval_q    <= tval;
        st_spp     <= priv_q[0];
        st_spie    <= st_sie;
        st_sie     <= 1'b0;
        priv_q     <= PRV_S;
      end else if (trap) begin
        epc_q     <= epc[DATA_WIDTH-1:2];
        cause_int <= intr;
        cause_q   <= cause;
        tval_q    <= tval;
        st_mpie   <= st_mie;
        st_mie    <= 1'b0;
        st_mpp    <= priv_q;
        priv_q    <= PRV_M;
      end else if (mret) begin
        st_mie    <= st_mpie;
        st_mpie   <= 1'b1;
        priv_q    <= st_mpp;
        st_mpp    <= LEAST;
        if (st_mpp != PRV_M) st_mprv <= 1'b0;   // back to a lower mode
      end else if (sret && HAS_S) begin
        st_sie    <= st_spie;
        st_spie   <= 1'b1;
        priv_q    <= {1'b0, st_spp};
        st_spp    <= 1'b0;
        st_mprv   <= 1'b0;                      // never back to machine mode
      end
    end
  end

endmodule
