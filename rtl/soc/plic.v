// plic.v - interrupt controller compatible with SiFive's PLIC (SOC-2): "sifive,plic-1.0.0"
// in the device tree, as Linux and OpenSBI use it.
//
// Sources 1..NSRC (there is no source 0). Contexts 0..NCTX-1: context 0 is hart 0 in machine
// mode, context 1 hart 0 in supervisor mode, as on QEMU's virt board. On this SoC source 1 is
// the UART and source 2 the accelerator.
//
// Registers (byte offsets in the PLIC's 64 MB window), all 32 bits:
//   0x000000 + 4 x s        priority of source s (PRIO_BITS bits). 0: it never interrupts
//   0x001000                pending bits of sources 0..31 (read only)
//   0x002000 + 0x80 x c     enable bits of context c, sources 0..31
//   0x200000 + 0x1000 x c   priority threshold of context c: only higher priorities interrupt it
//   0x200004 + 0x1000 x c   claim (read): the pending source enabled for context c with the
//                           highest priority above the threshold (on a tie, the lowest number),
//                           or 0 if there is none. That source stops being pending.
//                           complete (write): the source number, once the handler is done
// Everything else reads as 0 and ignores writes.
//
// Every source is level-triggered: it becomes pending while its input is 1, unless it has been
// claimed and not yet completed (its gateway is closed). After the completion it becomes
// pending again if its input is still 1. A completion for a source that is not enabled for
// that context is ignored, as the specification says.
//
// eip[c] = 1 while context c has a pending, enabled source above its threshold.
//
// Bus: one access per cycle, like the CLINT: a claim takes effect at the clock edge where
// re = 1, and rdata shows the register at addr in that cycle. The SoC makes every device
// access happen exactly once.
module plic #(
  parameter NSRC      = 2,              // sources 1..NSRC, at most 31
  parameter NCTX      = 2,              // contexts
  parameter PRIO_BITS = 3
) (
  input                 clk,
  input                 reset,
  input                 we,
  input                 re,
  input      [25:0]     addr,           // byte offset in the window; bits 1:0 are ignored
  input      [31:0]     wdata,
  output reg [31:0]     rdata,
  input      [NSRC:1]   src,            // interrupt inputs (levels)
  output     [NCTX-1:0] eip
);

  reg [PRIO_BITS-1:0] prio      [1:NSRC];
  reg [NSRC:1]        enable    [0:NCTX-1];
  reg [PRIO_BITS-1:0] threshold [0:NCTX-1];
  reg [NSRC:1]        pending;
  reg [NSRC:1]        claimed;          // claimed and not yet completed: gateway closed

  // ---------------- the source each context would claim ----------------
  reg [4:0]           best_id [0:NCTX-1];
  reg [PRIO_BITS-1:0] best_pr [0:NCTX-1];
  reg [NCTX-1:0]      fire;
  integer c, s;
  always @(*) begin
    for (c = 0; c < NCTX; c = c + 1) begin
      best_id[c] = 5'd0;
      best_pr[c] = {PRIO_BITS{1'b0}};
      for (s = 1; s <= NSRC; s = s + 1)
        if (pending[s] && enable[c][s] && prio[s] > best_pr[c]) begin   // ">": the lowest wins a tie
          best_id[c] = s[4:0];
          best_pr[c] = prio[s];
        end
      fire[c] = (best_pr[c] > threshold[c]);
    end
  end
  assign eip = fire;

  // ---------------- address decode ----------------
  wire        unused_addr = &{1'b0, addr[1:0]};                 // word accesses only
  wire        a_prio  = (addr[25:12] == 14'd0);                    // 0x000000 - 0x000ffc
  wire [31:0] a_src   = {22'd0, addr[11:2]};
  wire        a_pend  = (addr[25:2] == 24'h000400);                // 0x001000
  wire        a_en    = (addr[25:21] == 5'd0) && (addr[20:7] >= 14'd64) && (addr[6:2] == 5'd0);
  wire [31:0] a_en_c  = {18'd0, addr[20:7]} - 32'd64;              // (0x002000 >> 7) = 64
  wire        a_ctx   = (addr[25:21] != 5'd0);                     // 0x200000 and above
  wire [31:0] a_cx    = {18'd0, addr[25:12]} - 32'h200;            // (0x200000 >> 12)
  wire        a_thr   = a_ctx && (addr[11:2] == 10'd0);
  wire        a_claim = a_ctx && (addr[11:2] == 10'd1);

  always @(*) begin                    // the address ranges never overlap
    rdata = 32'd0;
    for (s = 1; s <= NSRC; s = s + 1)
      if (a_prio && a_src == s) rdata[PRIO_BITS-1:0] = prio[s];
    if (a_pend) rdata[NSRC:1] = pending;
    for (c = 0; c < NCTX; c = c + 1) begin
      if (a_en    && a_en_c == c) rdata[NSRC:1]        = enable[c];
      if (a_thr   && a_cx   == c) rdata[PRIO_BITS-1:0] = threshold[c];
      if (a_claim && a_cx   == c) rdata[4:0]           = fire[c] ? best_id[c] : 5'd0;
    end
  end

  // ---------------- state ----------------
  always @(posedge clk) begin
    if (reset) begin
      for (s = 1; s <= NSRC; s = s + 1) prio[s] <= {PRIO_BITS{1'b0}};
      for (c = 0; c < NCTX; c = c + 1) begin
        enable[c]    <= {NSRC{1'b0}};
        threshold[c] <= {PRIO_BITS{1'b0}};
      end
      pending <= {NSRC{1'b0}};
      claimed <= {NSRC{1'b0}};
    end else begin
      // gateways: a level that is 1 makes its source pending, unless it is being handled
      for (s = 1; s <= NSRC; s = s + 1)
        if (src[s] && !claimed[s]) pending[s] <= 1'b1;

      if (we) begin
        for (s = 1; s <= NSRC; s = s + 1)
          if (a_prio && a_src == s) prio[s] <= wdata[PRIO_BITS-1:0];
        for (c = 0; c < NCTX; c = c + 1) begin
          if (a_en  && a_en_c == c) enable[c]    <= wdata[NSRC:1];
          if (a_thr && a_cx   == c) threshold[c] <= wdata[PRIO_BITS-1:0];
          if (a_claim && a_cx == c)                                    // complete
            for (s = 1; s <= NSRC; s = s + 1)
              if (wdata == s && enable[c][s]) claimed[s] <= 1'b0;
        end
      end

      // claim: after the gateways, so that it wins for the source it takes
      if (re)
        for (c = 0; c < NCTX; c = c + 1)
          if (a_claim && a_cx == c && fire[c])
            for (s = 1; s <= NSRC; s = s + 1)
              if ({27'd0, best_id[c]} == s) begin
                pending[s] <= 1'b0;
                claimed[s] <= 1'b1;
              end
    end
  end

endmodule
