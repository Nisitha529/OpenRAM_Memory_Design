// RV32M divide: div, divu, rem, remu.
//
// Iterative, one quotient bit per cycle (restoring division on the operands'
// magnitudes), 33 cycles from start to result. The divide instruction waits in
// the execute stage while this runs; muldiv.v holds the earlier stages.
//
//   req      a divide instruction is in execute (its forwarded operands are on
//            a and b in the first cycle; they are captured then)
//   advance  the pipeline moves execute -> memory at the next edge
//   cancel   drop the divide in execute: something older, such as a trap, removes it.
//            stall goes low in the same cycle, so the pipeline can move on, and another
//            divide may start in the very next cycle
//   stall    the result is not ready: hold fetch, decode and execute
//   y        the result; valid while req is high and stall is low
//
// States: IDLE --req--> RUN (32 cycles) --> DONE --advance--> IDLE.
// Division by zero needs no iterations and goes straight to DONE. From every state,
// cancel or a missing req leads back to IDLE, so a dropped divide leaves nothing behind.
//
// Results follow the RISC-V specification, which has no divide traps:
//   x / 0   div, divu: all ones (-1)       rem, remu: x
//   -2^31 / -1   div: -2^31                rem: 0
// The second case needs no special handling: |-2^31| = 2^31 fits in 32 bits as
// an unsigned value, the quotient 2^31 is not negated (both operands are
// negative), and as a 32-bit value it is -2^31.
//
//   funct3[1:0]   instruction
//   00            div    signed quotient
//   01            divu   unsigned quotient
//   10            rem    signed remainder (sign of the dividend)
//   11            remu   unsigned remainder
module divider (
  input             clk,
  input             reset,
  input             req,
  input             advance,
  input             cancel,
  input      [31:0] a,         // dividend (rs1)
  input      [31:0] b,         // divisor  (rs2)
  input      [1:0]  funct3,
  output            stall,
  output reg [31:0] y
);

  localparam S_IDLE = 2'd0, S_RUN = 2'd1, S_DONE = 2'd2;

  reg  [1:0]  state;
  reg  [4:0]  count;           // iterations left - 1
  reg  [31:0] q;               // dividend magnitude, shifted out as quotient bits enter
  reg  [31:0] r;               // partial remainder (always < d, so 32 bits)
  reg  [31:0] d;               // divisor magnitude
  reg         rem_op;          // rem / remu
  reg         neg_q, neg_r;    // negate the quotient / remainder at the end

  wire        is_signed = ~funct3[0];
  wire        a_neg     = is_signed & a[31];
  wire        b_neg     = is_signed & b[31];
  wire [31:0] a_mag     = a_neg ? -a : a;
  wire [31:0] b_mag     = b_neg ? -b : b;

  // one restoring step: shift the next dividend bit into the remainder, then
  // subtract the divisor if it fits (the quotient bit is 1 when it does)
  wire [32:0] r_shift   = {r, q[31]};
  wire [33:0] r_sub     = {1'b0, r_shift} - {2'b0, d};
  wire        fits      = ~r_sub[33];
  wire [31:0] r_next    = fits ? r_sub[31:0] : r_shift[31:0];   // < d either way
  wire [31:0] q_next    = {q[30:0], fits};

  assign stall = req & ~cancel & (state != S_DONE);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      state  <= S_IDLE;
      count  <= 5'd0;
      q      <= 32'd0;
      r      <= 32'd0;
      d      <= 32'd0;
      rem_op <= 1'b0;
      neg_q  <= 1'b0;
      neg_r  <= 1'b0;
      y      <= 32'd0;
    end else if (cancel || !req) begin
      state  <= S_IDLE;
    end else begin
      case (state)
        S_IDLE: begin
          rem_op <= funct3[1];
          if (b == 32'd0) begin
            y     <= funct3[1] ? a : 32'hffff_ffff;
            state <= S_DONE;
          end else begin
            q     <= a_mag;
            r     <= 32'd0;
            d     <= b_mag;
            neg_q <= a_neg ^ b_neg;
            neg_r <= a_neg;
            count <= 5'd31;
            state <= S_RUN;
          end
        end

        S_RUN: begin
          q <= q_next;
          r <= r_next;
          if (count == 5'd0) begin
            // last step: the quotient and remainder are q_next / r_next
            if (rem_op)
              y <= neg_r ? -r_next : r_next;
            else
              y <= neg_q ? -q_next : q_next;
            state <= S_DONE;
          end
          count <= count - 5'd1;
        end

        S_DONE: if (advance)
          state <= S_IDLE;

        default: state <= S_IDLE;
      endcase
    end
  end

  // r_sub[32] is 0 whenever the divisor fits (the difference is < d)
  wire unused_bits = &{1'b0, r_sub[32]};

endmodule
