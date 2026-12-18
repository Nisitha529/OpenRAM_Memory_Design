// Machine-mode control and status registers (CSRs) and the trap state.
//
// Read (execute stage). A CSR instruction reads in execute: the controller makes
// the ALU compute 0 + rdata (alusrca = 1, alusrcb = 11), so the old value takes the
// ordinary ALU result path. exists and readonly let the controller raise an
// illegal-instruction trap for a CSR that is not here, or for a write to a
// read-only one (address bits 11:10 = 11).
//
// Write, trap and mret (memory stage). All of them happen at the commit point:
// the controller qualifies we, trap and mret with "no freeze", and makes the
// pipeline fetch again behind every CSR write and mret, so a later instruction
// never reads a stale value.
//
//   address   name                 contents
//   0x300     mstatus              MIE (bit 3), MPIE (bit 7); MPP (12:11) reads 11, the only mode
//   0x301     misa                 RV32IM (0x40001100); writes are ignored
//   0x304     mie                  MSIE (3), MTIE (7), MEIE (11)
//   0x305     mtvec                trap handler address (direct mode, 4-byte aligned)
//   0x340     mscratch             free for the trap handler
//   0x341     mepc                 address of the instruction that trapped
//   0x342     mcause               trap cause (bit 31: interrupt)
//   0x343     mtval                faulting address, or the illegal instruction's bits
//   0x344     mip                  pending interrupts: reads 0 until interrupts exist
//   0xB00     mcycle,   0xC00 cycle     clock cycles, low word (cycle: read-only)
//   0xB80     mcycleh,  0xC80 cycleh    high word
//   0xB02     minstret, 0xC02 instret   instructions committed, low word
//   0xB82     minstreth,0xC82 instreth  high word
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
module csr #(
  parameter HART_ID = 0
) (
  input             clk,
  input             reset,
  // read, execute stage
  input      [11:0] raddr,
  output reg [31:0] rdata,
  output reg        exists,       // raddr names a CSR that is implemented here
  output            readonly,     // raddr is in the read-only range
  input             commit_m,     // the instruction in the memory stage will commit
  // commit, memory stage: one cycle only, already qualified with "no freeze"
  input             retire,       // an instruction commits now: instret + 1
  input             we,           // a CSR instruction commits now: write waddr
  input      [11:0] waddr,
  input      [31:0] wdata,
  input             trap,         // take a trap now
  input      [3:0]  cause,
  input      [31:0] epc,
  input      [31:0] tval,
  input             mret,         // return from a trap now
  output     [31:0] mtvec,
  output     [31:0] mepc
);

  reg        st_mie, st_mpie;     // mstatus
  reg        ie_ms, ie_mt, ie_me; // mie
  reg [31:2] tvec_q;
  reg [31:0] scratch_q;
  reg [31:2] epc_q;
  reg        cause_int;
  reg [3:0]  cause_q;
  reg [31:0] tval_q;
  reg [63:0] cycle_q;
  reg [63:0] instret_q;

  assign mtvec    = {tvec_q, 2'b00};
  assign mepc     = {epc_q, 2'b00};
  assign readonly = (raddr[11:10] == 2'b11);

  wire [63:0] instret_now = instret_q + {63'd0, commit_m};

  // epc and mepc are 4-byte aligned: there are no compressed instructions
  wire unused_bits = &{1'b0, epc[1:0]};

  // ---------------- read ----------------
  always @(*) begin
    exists = 1'b1;
    case (raddr)
      12'h300: rdata = {19'd0, 2'b11, 3'd0, st_mpie, 3'd0, st_mie, 3'd0};
      12'h301: rdata = 32'h4000_1100;                       // MXL = 32, I, M
      12'h304: rdata = {20'd0, ie_me, 3'd0, ie_mt, 3'd0, ie_ms, 3'd0};
      12'h305: rdata = mtvec;
      12'h340: rdata = scratch_q;
      12'h341: rdata = mepc;
      12'h342: rdata = {cause_int, 27'd0, cause_q};
      12'h343: rdata = tval_q;
      12'h344: rdata = 32'd0;
      12'hB00, 12'hC00: rdata = cycle_q[31:0];
      12'hB80, 12'hC80: rdata = cycle_q[63:32];
      12'hB02, 12'hC02: rdata = instret_now[31:0];
      12'hB82, 12'hC82: rdata = instret_now[63:32];
      12'hF11, 12'hF12, 12'hF13, 12'hF15: rdata = 32'd0;
      12'hF14: rdata = HART_ID;
      default: begin
        rdata  = 32'd0;
        exists = 1'b0;
      end
    endcase
  end

  // ---------------- write, trap, mret ----------------
  always @(posedge clk or posedge reset) begin
    if (reset) begin
      st_mie    <= 1'b0;
      st_mpie   <= 1'b0;
      ie_ms     <= 1'b0;
      ie_mt     <= 1'b0;
      ie_me     <= 1'b0;
      tvec_q    <= 30'd0;
      scratch_q <= 32'd0;
      epc_q     <= 30'd0;
      cause_int <= 1'b0;
      cause_q   <= 4'd0;
      tval_q    <= 32'd0;
      cycle_q   <= 64'd0;
      instret_q <= 64'd0;
    end else begin
      // counters: a write replaces the count for that cycle
      if (we && waddr == 12'hB00)      cycle_q[31:0]  <= wdata;
      else if (we && waddr == 12'hB80) cycle_q[63:32] <= wdata;
      else                             cycle_q        <= cycle_q + 64'd1;

      if (we && waddr == 12'hB02)      instret_q[31:0]  <= wdata;
      else if (we && waddr == 12'hB82) instret_q[63:32] <= wdata;
      else if (retire)                 instret_q        <= instret_q + 64'd1;

      if (we) begin
        case (waddr)
          12'h300: begin st_mie <= wdata[3]; st_mpie <= wdata[7]; end
          12'h304: begin ie_ms <= wdata[3]; ie_mt <= wdata[7]; ie_me <= wdata[11]; end
          12'h305: tvec_q    <= wdata[31:2];
          12'h340: scratch_q <= wdata;
          12'h341: epc_q     <= wdata[31:2];
          12'h342: begin cause_int <= wdata[31]; cause_q <= wdata[3:0]; end
          12'h343: tval_q    <= wdata;
          default: ;                    // misa, mip and the counters: see above
        endcase
      end

      if (trap) begin
        epc_q     <= epc[31:2];
        cause_int <= 1'b0;
        cause_q   <= cause;
        tval_q    <= tval;
        st_mpie   <= st_mie;
        st_mie    <= 1'b0;
      end else if (mret) begin
        st_mie    <= st_mpie;
        st_mpie   <= 1'b1;
      end
    end
  end

endmodule
