// tb_plic.v - unit test of rtl/soc/plic.v (sim/run.sh plic).
// Directed checks of the rules first: reset values, register widths, level-triggered
// gateways, claim and complete, priority, ties, threshold, two contexts, a completion that
// must be ignored. Then a long random run: interrupt levels change at random while random
// register accesses (claims, completions, writes, reads of any address) go on, and a model
// of the specification written here in another style must agree with the PLIC on every read
// and on both interrupt outputs in every cycle.
// Parameters: NSRC, NCTX, PRIO_BITS (run.sh also checks 31 sources, 3 contexts, 5 bits).
`timescale 1ns/1ps
module tb_plic;
  parameter NSRC = 2, NCTX = 2, PRIO_BITS = 3, CYCLES = 200000, SEED = 1;

  reg clk = 1'b0;
  always #5 clk = ~clk;
  reg             reset = 1'b1;
  reg             we = 1'b0, re = 1'b0;
  reg  [25:0]     addr = 26'd0;
  reg  [31:0]     wdata = 32'd0;
  wire [31:0]     rdata;
  reg  [NSRC:1]   src = {NSRC{1'b0}};
  wire [NCTX-1:0] eip;

  plic #(.NSRC(NSRC), .NCTX(NCTX), .PRIO_BITS(PRIO_BITS)) dut (
    .clk(clk), .reset(reset), .we(we), .re(re), .addr(addr), .wdata(wdata), .rdata(rdata),
    .src(src), .eip(eip));

  integer errors = 0, checks = 0;
  task check(input [8*64-1:0] what, input [31:0] got, input [31:0] exp);
    begin
      checks = checks + 1;
      if (got !== exp) begin
        errors = errors + 1;
        if (errors <= 20) $display("FAIL    : %0s: got %h, expected %h (time %0t)", what, got, exp, $time);
      end
    end
  endtask

  // ---------------- the model ----------------
  localparam [31:0] PMASK = (32'd1 << PRIO_BITS) - 32'd1;
  localparam [31:0] SMASK = ((32'd1 << NSRC) - 32'd1) << 1;    // bits 1..NSRC
  reg [31:0] m_prio [0:31];
  reg [31:0] m_en   [0:7];
  reg [31:0] m_thr  [0:7];
  reg [31:0] m_pend, m_claimed;

  function [31:0] m_claim(input integer c);                    // what a claim returns now
    integer i;
    reg [31:0] bp, bi;
    begin
      bp = 0; bi = 0;
      for (i = 1; i <= NSRC; i = i + 1)
        if (m_pend[i] && m_en[c][i] && m_prio[i] > bp) begin
          bp = m_prio[i];
          bi = i;
        end
      m_claim = (bp > m_thr[c]) ? bi : 32'd0;
    end
  endfunction

  function [31:0] m_read(input [25:0] a_in);
    reg [25:0] a;
    integer c;
    begin
      a = {a_in[25:2], 2'b00};
      m_read = 32'd0;
      if (a < 26'h1000) begin
        if (a / 4 >= 1 && a / 4 <= NSRC) m_read = m_prio[a / 4];
      end else if (a == 26'h1000) begin
        m_read = m_pend;
      end else if (a >= 26'h2000 && a < 26'h200000) begin
        if ((a - 26'h2000) % 128 == 0 && (a - 26'h2000) / 128 < NCTX) m_read = m_en[(a - 26'h2000) / 128];
      end else if (a >= 26'h200000) begin
        c = (a - 26'h200000) / 4096;
        if (c < NCTX) begin
          if (a % 4096 == 0) m_read = m_thr[c];
          if (a % 4096 == 4) m_read = m_claim(c);
        end
      end
    end
  endfunction

  // the model's clock edge: everything is decided from the state before the edge
  reg [31:0] snap_claimed, claim_id;
  integer    claim_c, i;
  always @(posedge clk) begin
    if (reset) begin
      for (i = 0; i < 32; i = i + 1) m_prio[i] = 32'd0;
      for (i = 0; i < 8; i = i + 1) begin m_en[i] = 32'd0; m_thr[i] = 32'd0; end
      m_pend = 32'd0;
      m_claimed = 32'd0;
    end else begin
      snap_claimed = m_claimed;
      claim_id = 32'd0;
      claim_c = -1;
      if (re && addr >= 26'h200000 && addr[11:2] == 10'd1 && (addr - 26'h200000) / 4096 < NCTX) begin
        claim_c = (addr - 26'h200000) / 4096;
        claim_id = m_claim(claim_c);
      end
      for (i = 1; i <= NSRC; i = i + 1)
        if (src[i] && !snap_claimed[i]) m_pend[i] = 1'b1;
      if (we) begin
        if (addr < 26'h1000 && addr[11:2] >= 1 && addr[11:2] <= NSRC) m_prio[addr[11:2]] = wdata & PMASK;
        if (addr >= 26'h2000 && addr < 26'h200000 && addr[6:2] == 5'd0 && (addr - 26'h2000) / 128 < NCTX)
          m_en[(addr - 26'h2000) / 128] = wdata & SMASK;
        if (addr >= 26'h200000 && (addr - 26'h200000) / 4096 < NCTX) begin
          if (addr[11:2] == 10'd0) m_thr[(addr - 26'h200000) / 4096] = wdata & PMASK;
          if (addr[11:2] == 10'd1 && wdata >= 1 && wdata <= NSRC && m_en[(addr - 26'h200000) / 4096][wdata])
            m_claimed[wdata] = 1'b0;
        end
      end
      if (claim_id != 0) begin
        m_pend[claim_id] = 1'b0;
        m_claimed[claim_id] = 1'b1;
      end
    end
  end

  // ---------------- bus helpers ----------------
  task wr(input [25:0] a, input [31:0] d);
    begin @(negedge clk); we = 1'b1; addr = a; wdata = d; @(negedge clk); we = 1'b0; end
  endtask
  reg [31:0] r;
  task rd(input [25:0] a);
    begin @(negedge clk); re = 1'b1; addr = a; #1 r = rdata; @(negedge clk); re = 1'b0; end
  endtask
  function [25:0] PRIO(input integer s); PRIO = 4 * s; endfunction
  function [25:0] ENAB(input integer c); ENAB = 26'h2000 + 26'h80 * c; endfunction
  function [25:0] THRS(input integer c); THRS = 26'h200000 + 26'h1000 * c; endfunction
  function [25:0] CLMC(input integer c); CLMC = 26'h200004 + 26'h1000 * c; endfunction
  task expect_rd(input [25:0] a, input [31:0] exp, input [8*64-1:0] what);
    begin rd(a); check(what, r, exp); end
  endtask

  // every cycle: the interrupt outputs agree with the model
  integer ce;
  always @(negedge clk) if (!reset) begin
    #2;
    for (ce = 0; ce < NCTX; ce = ce + 1) check("eip agrees with the model", eip[ce], m_claim(ce) != 0);
  end

  integer n, op, s, k, c, seed, claims_made, completes_made, fires;
  initial begin
    seed = SEED;
    repeat (3) @(posedge clk);
    reset = 1'b0;

    // ---- directed ----
    expect_rd(PRIO(1), 0, "priority after reset");
    expect_rd(26'h1000, 0, "pending after reset");
    expect_rd(ENAB(0), 0, "enable after reset");
    expect_rd(THRS(0), 0, "threshold after reset");
    expect_rd(CLMC(0), 0, "claim with nothing pending");
    wr(PRIO(1), 32'hffffffff);  expect_rd(PRIO(1), PMASK, "priority has PRIO_BITS bits");
    wr(PRIO(0), 32'h7);         expect_rd(PRIO(0), 0, "source 0 does not exist");
    wr(ENAB(0), 32'hffffffff);  expect_rd(ENAB(0), SMASK, "enable bits only for sources 1..NSRC");
    wr(THRS(0), 32'hffffffff);  expect_rd(THRS(0), PMASK, "threshold has PRIO_BITS bits");
    wr(THRS(0), 0);
    wr(ENAB(0), 32'h2);         // source 1 only
    wr(PRIO(1), 1);
    @(negedge clk) src[1] = 1'b1;
    @(negedge clk);
    expect_rd(26'h1000, 32'h2, "a level of 1 makes source 1 pending");
    check("context 0 interrupted", eip[0], 1'b1);
    expect_rd(CLMC(0), 1, "claim returns source 1");
    check("claimed: not pending, gateway closed, no interrupt", eip[0], 1'b0);
    expect_rd(26'h1000, 0, "claimed: not pending although its input is still 1");
    wr(CLMC(0), 1);             // complete
    @(negedge clk);
    check("completed while still 1: pending again", eip[0], 1'b1);
    @(negedge clk) src[1] = 1'b0;
    @(negedge clk);
    check("the input drops: it stays pending until claimed", eip[0], 1'b1);
    expect_rd(CLMC(0), 1, "claim source 1 again");
    wr(CLMC(0), 1);
    @(negedge clk);
    check("completed with its input 0: nothing", eip[0], 1'b0);
    if (NSRC >= 2) begin
      wr(ENAB(0), 32'h6);  wr(PRIO(1), 2);  wr(PRIO(2), 5);
      @(negedge clk) begin src[1] = 1'b1; src[2] = 1'b1; end
      @(negedge clk);
      expect_rd(CLMC(0), 2, "the higher priority first");
      expect_rd(CLMC(0), 1, "then the lower");
      expect_rd(CLMC(0), 0, "both claimed: nothing left");
      wr(PRIO(2), 2);
      wr(CLMC(0), 2);  wr(CLMC(0), 1);
      @(negedge clk);
      expect_rd(CLMC(0), 1, "equal priorities: the lower number first");
      wr(CLMC(0), 1);
      wr(THRS(0), 2);
      @(negedge clk);
      check("priority not above the threshold: no interrupt", eip[0], 1'b0);
      expect_rd(CLMC(0), 0, "and nothing to claim");
      wr(THRS(0), 1);
      @(negedge clk);
      check("threshold lowered: interrupt", eip[0], 1'b1);
      if (NCTX >= 2) begin
        wr(ENAB(1), 32'h4);   // context 1: source 2 only
        @(negedge clk);
        check("context 1 sees source 2", eip[1], 1'b1);
        expect_rd(CLMC(1), 2, "context 1 claims source 2");
        expect_rd(CLMC(0), 1, "context 0 still gets source 1");
        wr(ENAB(0), 32'h2);
        wr(CLMC(0), 2);       // source 2 is not enabled for context 0: ignored
        @(negedge clk);
        check("completion for a source not enabled there is ignored", eip[1], 1'b0);
        wr(CLMC(1), 2);       // the right one
        @(negedge clk);
        check("completed by context 1: pending again", eip[1], 1'b1);
        wr(ENAB(1), 0);
      end
      wr(THRS(0), 0);
    end
    @(negedge clk) src = {NSRC{1'b0}};

    // ---- random, against the model ----
    claims_made = 0; completes_made = 0; fires = 0;
    for (n = 0; n < CYCLES; n = n + 1) begin
      @(negedge clk);
      we = 1'b0; re = 1'b0;
      for (s = 1; s <= NSRC; s = s + 1)
        if ($random(seed) % 16 == 0) src[s] = ~src[s];
      op = {$random(seed)} % 100;
      c  = {$random(seed)} % NCTX;
      s  = {$random(seed)} % (NSRC + 2);                       // 0 and NSRC+1 do not exist
      if (op < 30) begin                                       // claim
        re = 1'b1; addr = CLMC(c);
      end else if (op < 50) begin                              // complete: mostly a claimed source
        we = 1'b1; addr = CLMC(c);
        wdata = ({$random(seed)} % 4 == 0) ? {$random(seed)} : s;
      end else if (op < 58) begin
        we = 1'b1; addr = PRIO(s); wdata = {$random(seed)};
      end else if (op < 66) begin
        we = 1'b1; addr = ENAB(c); wdata = {$random(seed)};
      end else if (op < 72) begin
        we = 1'b1; addr = THRS(c); wdata = {$random(seed)} % (PMASK + 2);
      end else begin                                           // read anything
        re = 1'b1;
        k = {$random(seed)} % 8;
        case (k)
          0: addr = PRIO(s);
          1: addr = 26'h1000;
          2: addr = ENAB(c);
          3: addr = THRS(c);
          4: addr = CLMC(c);
          5: addr = {$random(seed)} & 26'h3ffffff;                // any address
          6: addr = 26'h200000 + 26'h1000 * NCTX + ({$random(seed)} % 8) * 4;   // past the contexts
          default: addr = ENAB(c) + ({$random(seed)} % 4) + 4 * ({$random(seed)} % 2);  // odd bits
        endcase
      end
      #1;
      if (re) check("read agrees with the model", rdata, m_read(addr));
      if (re && addr == CLMC(c) && rdata != 0) claims_made = claims_made + 1;
      if (we && addr == CLMC(c) && wdata >= 1 && wdata <= NSRC && m_en[c][wdata] && m_claimed[wdata])
        completes_made = completes_made + 1;
      if (eip != 0) fires = fires + 1;
    end
    @(negedge clk); we = 1'b0; re = 1'b0;
    $display("Random  : %0d cycles, %0d claims, %0d completions, an interrupt output on in %0d cycles",
             CYCLES, claims_made, completes_made, fires);
    if (claims_made < CYCLES / 100) begin
      errors = errors + 1;
      $display("FAIL    : too few claims, the random run did not test much");
    end
    if (errors == 0) $display("PASS    : plic (%0d sources, %0d contexts, %0d-bit priorities), %0d checks",
                              NSRC, NCTX, PRIO_BITS, checks);
    else             $display("FAIL    : plic, %0d of %0d checks failed", errors, checks);
    $finish;
  end
endmodule
