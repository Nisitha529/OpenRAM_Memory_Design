// Unit testbench: random CPU requests -> l1d (OpenCache RTL + OpenRAM SRAM models) -> DRAM
//
// Checks:
//   1. Every read returns the value a flat "golden" memory says it should.
//   2. Write-through: the cache answers a write in the very cycle DRAM accepts it, so one
//      clock edge later DRAM holds it.
//   3. Invalidating the cache (a reset in the middle of the traffic) loses nothing.
//   4. At the end DRAM holds every written byte, without any flush.
// Writes use random byte masks (wmask), plus some full-word writes.
// Also reports hit/miss counts (a request with no stall cycles is a hit).
//
// The cache addresses 64 MB (24-bit word addresses, 17-bit tags). The traffic uses four tags
// spread over all tag bits (0, 1, 0x10000, 0x1ffff) and 8 of the 32 sets, so lines keep
// colliding in the direct-mapped cache. The golden memory and the DRAM model hold only
// those lines: a line address is mapped to {which of the four tags, set}.
`timescale 1ns/1ps
module tb_l1d;

  localparam TAG_W = 17, SET_W = 5, OFF_W = 2;
  localparam ADDR_W = TAG_W + SET_W + OFF_W;   // 24-bit word address
  localparam WORD_W = 32, WORDS = 4;
  localparam LINE_W = WORD_W * WORDS;          // 128-bit line
  localparam LADDR_W = ADDR_W - OFF_W;         // 22-bit line address
  localparam CLINE_W = 2 + SET_W;              // lines the testbench keeps: {tag number, set}
  localparam CWORD_W = CLINE_W + OFF_W;
  localparam [TAG_W-1:0] TAG0 = 17'h00000, TAG1 = 17'h00001, TAG2 = 17'h10000, TAG3 = 17'h1ffff;
  localparam NUM_OPS = 2000;
  localparam CLK_HALF = 5;

  reg clk = 1;
  reg rst = 0;
  reg cache_csb = 1, cache_web = 1;
  reg  [ADDR_W-1:0] cache_addr = 0;
  reg  [WORD_W-1:0] cache_din  = 0;
  reg  [3:0]        cache_wmask = 4'hf;
  wire [WORD_W-1:0] cache_dout;
  wire cache_stall;

  wire dram_csb, dram_web, dram_stall;
  wire [LADDR_W-1:0] dram_addr;
  wire [LINE_W-1:0]  dram_din, dram_dout;

  always #(CLK_HALF) clk = ~clk;

  function [TAG_W-1:0] tag_of(input [1:0] n);
    tag_of = (n == 2'd0) ? TAG0 : (n == 2'd1) ? TAG1 : (n == 2'd2) ? TAG2 : TAG3;
  endfunction
  // the testbench's line number for a line address of the cache
  reg bad_line = 1'b0;
  function [CLINE_W-1:0] cline(input [LADDR_W-1:0] la);
    reg [1:0] n;
    begin
      n = (la[LADDR_W-1:SET_W] == TAG1) ? 2'd1 : (la[LADDR_W-1:SET_W] == TAG2) ? 2'd2 :
          (la[LADDR_W-1:SET_W] == TAG3) ? 2'd3 : 2'd0;
      cline = {n, la[SET_W-1:0]};
    end
  endfunction
  always @(posedge clk)
    if (!dram_csb && dram_addr[LADDR_W-1:SET_W] != TAG0 && dram_addr[LADDR_W-1:SET_W] != TAG1 &&
        dram_addr[LADDR_W-1:SET_W] != TAG2 && dram_addr[LADDR_W-1:SET_W] != TAG3)
      bad_line = 1'b1;                       // the cache asked for a line it was never given

  l1d dut (
    .clk(clk), .rst(rst),
    .csb(cache_csb), .web(cache_web), .addr(cache_addr),
    .din(cache_din), .wmask(cache_wmask), .dout(cache_dout), .stall(cache_stall),
    .main_csb(dram_csb), .main_web(dram_web), .main_addr(dram_addr),
    .main_din(dram_din), .main_dout(dram_dout), .main_stall(dram_stall)
  );

  dram #(.WORD_WIDTH(LINE_W), .ADDR_WIDTH(CLINE_W)) mem (
    .clk(clk), .rst(rst), .csb(dram_csb), .web(dram_web),
    .addr(cline(dram_addr)), .din(dram_din), .dout(dram_dout), .stall(dram_stall)
  );

  // Golden reference: what memory *should* contain, word by word
  reg [WORD_W-1:0] golden [0:(1<<CWORD_W)-1];

  integer i, n, stalls, errors = 0, hits = 0, misses = 0, reads = 0, writes = 0, resets = 0;
  reg [CWORD_W-1:0] c;                       // the testbench's word number: {tag number, set, offset}
  reg [1:0]        t;
  reg [SET_W-1:0]  s;
  reg [OFF_W-1:0]  o;
  reg [WORD_W-1:0] d;
  reg [3:0]        m;
  reg is_write;

  function [ADDR_W-1:0] addr_of(input [CWORD_W-1:0] w);
    addr_of = {tag_of(w[CWORD_W-1:CWORD_W-2]), w[SET_W+OFF_W-1:0]};
  endfunction

  // DRAM must hold the word the golden model has
  task check_dram(input [CWORD_W-1:0] w, input [8*12-1:0] when);
    begin
      if (mem.memory[w[CWORD_W-1:OFF_W]][w[OFF_W-1:0]*WORD_W +: WORD_W] !== golden[w]) begin
        if (errors < 10)
          $display("DRAM MISMATCH %0s: addr=%h expected=%h DRAM=%h", when, addr_of(w), golden[w],
                   mem.memory[w[CWORD_W-1:OFF_W]][w[OFF_W-1:0]*WORD_W +: WORD_W]);
        errors = errors + 1;
      end
    end
  endtask

  // Wait out stall cycles; returns number of stalled cycles
  task wait_stall(output integer cycles);
    begin
      cycles = 0;
      while (cache_stall) begin
        #(CLK_HALF * 2);
        cycles = cycles + 1;
      end
    end
  endtask

  // One CPU request: inputs change 1 ns before a posedge, as in OpenCache's own TB
  task access(input w, input [CWORD_W-1:0] wn, input [WORD_W-1:0] data, input [3:0] mask);
    begin
      cache_csb = 0; cache_web = !w; cache_addr = addr_of(wn); cache_din = data; cache_wmask = mask;
      #(CLK_HALF * 2);
      wait_stall(stalls);
      if (stalls == 0) hits = hits + 1; else misses = misses + 1;
      if (!w && cache_dout !== golden[wn]) begin
        if (errors < 10)
          $display("READ MISMATCH addr=%h expected=%h got=%h", addr_of(wn), golden[wn], cache_dout);
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    $dumpfile("tb_l1d.vcd");
    $dumpvars(0, tb_l1d);

    // Fill DRAM with random data and mirror it into the golden model
    for (i = 0; i < (1 << CLINE_W); i = i + 1) begin
      mem.memory[i] = {$random, $random, $random, $random};
      for (n = 0; n < WORDS; n = n + 1)
        golden[{i[CLINE_W-1:0], n[OFF_W-1:0]}] = mem.memory[i][n*WORD_W +: WORD_W];
    end

    // Reset (the cache clears its tag array, so it stalls for a while)
    #(CLK_HALF * 2 - 1);
    rst = 1; #(CLK_HALF * 2); rst = 0;
    wait_stall(stalls);
    $display("Reset done after %0d stall cycles", stalls);

    // Random reads/writes
    for (i = 0; i < NUM_OPS; i = i + 1) begin
      is_write = $random;
      t = {$random} % 4;
      s = {$random} % 8;
      o = {$random} % 4;
      c = {t, s, o};
      d = $random;
      m = (i % 4 == 0) ? 4'hf : $random;     // every 4th write a full word
      if (is_write) begin
        access(1, c, d, m);
        for (n = 0; n < 4; n = n + 1)
          if (m[n]) golden[c][n*8 +: 8] = d[n*8 +: 8];
        cache_csb = 1;                    // no new request at the edge where DRAM takes the write
        #(CLK_HALF * 2);
        check_dram(c, "after write");
        writes = writes + 1;
      end else begin
        access(0, c, 0, 4'hf);
        reads = reads + 1;
      end
      // now and then invalidate the whole cache: with write-through nothing is lost
      if (i % 500 == 250) begin
        cache_csb = 1;
        rst = 1; #(CLK_HALF * 2); rst = 0;
        wait_stall(stalls);
        resets = resets + 1;
      end
    end

    // No flush: DRAM must already hold everything
    cache_csb = 1;
    #(CLK_HALF * 2 * 5);
    for (i = 0; i < (1 << CWORD_W); i = i + 1)
      check_dram(i[CWORD_W-1:0], "at the end");
    if (bad_line) begin
      $display("DRAM: the cache asked for a line it was never given (a tag bit is lost)");
      errors = errors + 1;
    end

    $display("--------------------------------------------");
    $display("Requests: %0d (%0d reads, %0d writes)", NUM_OPS, reads, writes);
    $display("Hits: %0d  Misses: %0d  Hit rate: %0d%%  (a write that goes on to DRAM counts as a miss)",
             hits, misses, hits * 100 / NUM_OPS);
    $display("Cache invalidated %0d times in between", resets);
    if (errors == 0) $display("PASS: all reads correct, DRAM up to date after every write, no flush needed");
    else             $display("FAIL: %0d errors", errors);
    $display("--------------------------------------------");
    $finish;
  end
endmodule
