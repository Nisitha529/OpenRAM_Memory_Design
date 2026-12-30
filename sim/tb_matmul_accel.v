// Self-checking testbench for rtl/accel/matmul_accel.v, driven only through
// its register bus, the way the CPU uses it, plus a memory model on its DMA port.
//   run()     compute-only jobs: write A and B over the bus, start, poll STATUS,
//             read C over the bus
//   run_dma() DMA jobs: A and B placed in memory, start with CTRL = 3, poll,
//             then check C in memory
// Results are compared with a 64-bit reference product. Then the other registers:
//   test_id()       ID and CONFIG
//   test_sizes()    sizes the block cannot handle: refused at once, no memory access
//   test_irq()      the interrupt: enable, level, clear, and a clear in the cycle a job ends
//   test_stop()     a stop in every cycle of a job, without and with other traffic on the
//                   memory port; the next job must work as if nothing had happened
//
//   +define+N=<n>   physical array size (default 8)
//   +define+NODUMP  no waveform (gate-level netlists)
`timescale 1ns/1ps
module tb_matmul_accel;

`ifndef N
  `define N 8
`endif
  localparam N   = `N;
  localparam MAX = 16;
  localparam DW  = 16;
  localparam AW  = 40;

  reg clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  reg         sel = 0, we = 0;
  reg  [12:0] addr = 0;
  reg  [31:0] wdata = 0;
  wire [31:0] rdata;
  wire        busy, done, irq;

  wire         m_csb, m_web, m_stall;
  wire [27:0]  m_addr;                 // byte address bits 31:4; the model below keeps 14 of them
  wire [127:0] m_din, m_dout;
  reg          m_err = 0;              // "a DMA request was refused" (the SoC's guard)

  matmul_accel #(.N(N), .MAX_DIM(MAX), .DATA_WIDTH(DW), .ACC_WIDTH(AW)) dut (
    .clk(clk), .rst_n(rst_n),
    .sel(sel), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
    .busy(busy), .done(done), .irq(irq),
    .m_csb(m_csb), .m_web(m_web), .m_addr(m_addr), .m_din(m_din),
    .m_dout(m_dout), .m_stall(m_stall), .m_err(m_err)
  );

  // Main memory with multi-cycle stalls, one 128-bit line per address. With contention = 1
  // somebody else uses it now and then, as behind the SoC's arbiter: a request then finds the
  // port stalled and has to wait (never while an accepted one is still being answered).
  wire         mem_stall;
  reg          hold = 0, outstanding = 0, contention = 0;
  integer      requests = 0;           // accepted so far
  wire         accept = !m_csb && !m_stall;
  assign m_stall = mem_stall | hold;
  always @(posedge clk) begin
    if (accept)
      requests <= requests + 1;
    outstanding <= accept || (outstanding && m_stall);
    hold        <= contention && !(accept || (outstanding && m_stall)) && ($random % 3 != 0);
  end
  dram #(.WORD_WIDTH(128), .ADDR_WIDTH(14)) mem (
    .clk(clk), .rst(!rst_n), .csb(m_csb | hold), .web(m_web), .addr(m_addr[13:0]),
    .din(m_din), .dout(m_dout), .stall(mem_stall)
  );

  // 32-bit word access to the memory model (word address = byte address / 4)
  task mem_wr(input integer waddr, input [31:0] d);
    mem.memory[waddr / 4][(waddr % 4)*32 +: 32] = d;
  endtask
  function [31:0] mem_rd(input integer waddr);
    mem_rd = mem.memory[waddr / 4][(waddr % 4)*32 +: 32];
  endfunction

  reg signed [DW-1:0] A [0:MAX-1][0:MAX-1];
  reg signed [DW-1:0] B [0:MAX-1][0:MAX-1];
  reg signed [63:0]   C [0:MAX-1][0:MAX-1];

  integer i, j, k, errors = 0, tests = 0, cycles;
  reg     quiet = 0;                   // no line for each product that passes
  reg [31:0] lo, hi, st;

  // ---- bus transactions: request taken at the rising edge, data next cycle ----
  task bus_write(input [12:0] a, input [31:0] d);
    begin
      @(negedge clk); sel = 1; we = 1; addr = a; wdata = d;
      @(negedge clk); sel = 0; we = 0;
    end
  endtask

  task bus_read(input [12:0] a, output [31:0] d);
    begin
      @(negedge clk); sel = 1; we = 0; addr = a;
      @(negedge clk); sel = 0; d = rdata;
    end
  endtask

  // kind 0: random, 1: all -32768, 2: small values
  task run(input integer M, input integer K, input integer P, input integer kind, input [8*28-1:0] name);
    integer bad;
    begin
      for (i = 0; i < M; i = i + 1)
        for (k = 0; k < K; k = k + 1) begin
          A[i][k] = (kind == 1) ? -16'sd32768 : (kind == 2) ? ($random % 8) : $random;
          bus_write(13'h0400 + 4*(i*16 + k), {16'd0, A[i][k]});
        end
      for (k = 0; k < K; k = k + 1)
        for (j = 0; j < P; j = j + 1) begin
          B[k][j] = (kind == 1) ? -16'sd32768 : (kind == 2) ? ($random % 8) : $random;
          bus_write(13'h0800 + 4*(k*16 + j), {16'd0, B[k][j]});
        end
      for (i = 0; i < M; i = i + 1)
        for (j = 0; j < P; j = j + 1) begin
          C[i][j] = 0;
          for (k = 0; k < K; k = k + 1)
            C[i][j] = C[i][j] + A[i][k] * B[k][j];
        end

      bus_write(13'h0008, (P << 16) | (K << 8) | M);
      bus_write(13'h0000, 32'd1);
      cycles = 1;
      bus_read(13'h0004, st);
      while (!st[1]) begin
        bus_read(13'h0004, st);
        cycles = cycles + 2;
      end

      bad = 0;
      for (i = 0; i < M; i = i + 1)
        for (j = 0; j < P; j = j + 1) begin
          bus_read(13'h1000 + 8*(i*16 + j),     lo);
          bus_read(13'h1000 + 8*(i*16 + j) + 4, hi);
          if ({hi, lo} !== C[i][j]) begin
            if (bad < 3) $display("  MISMATCH C[%0d][%0d]: expected %0d, got %0d", i, j, C[i][j], $signed({hi, lo}));
            bad = bad + 1;
          end
        end
      tests = tests + 1;
      errors = errors + bad;
      if (bad || !quiet)
        $display("%-28s %2dx%2d * %2dx%2d  %4d cycles  %s", name, M, K, K, P, cycles, bad ? "FAIL" : "pass");
    end
  endtask

  // DMA job: A at byte 0x1000, B at 0x2000, C at 0x3000 of the memory model, which the
  // accelerator gets as full 32-bit addresses in RAM (0x8000_1000 ...): the model keeps the low
  // 14 bits of the line address. The base registers must read back all 32 bits (ACC-3).
  localparam BA = 32'h1000, BB = 32'h2000, BC = 32'h3000, RAM = 32'h8000_0000;
  task run_dma(input integer M, input integer K, input integer P, input integer kind, input [8*28-1:0] name);
    integer bad, e;
    begin
      for (e = 0; e < 4096; e = e + 1) mem_wr(BC/4 + e, 32'hdeadbeef);
      for (i = 0; i < M; i = i + 1)
        for (k = 0; k < K; k = k + 1) begin
          A[i][k] = (kind == 1) ? -16'sd32768 : (kind == 2) ? ($random % 8) : $random;
          mem_wr(BA/4 + i*K + k, {{16{A[i][k][15]}}, A[i][k]});
        end
      for (k = 0; k < K; k = k + 1)
        for (j = 0; j < P; j = j + 1) begin
          B[k][j] = (kind == 1) ? -16'sd32768 : (kind == 2) ? ($random % 8) : $random;
          mem_wr(BB/4 + k*P + j, {{16{B[k][j][15]}}, B[k][j]});
        end
      for (i = 0; i < M; i = i + 1)
        for (j = 0; j < P; j = j + 1) begin
          C[i][j] = 0;
          for (k = 0; k < K; k = k + 1)
            C[i][j] = C[i][j] + A[i][k] * B[k][j];
        end

      bus_write(13'h000C, RAM | BA);
      bus_write(13'h0010, RAM | BB);
      bus_write(13'h0014, RAM | BC);
      bus_write(13'h0008, (P << 16) | (K << 8) | M);
      bad = 0;
      bus_read(13'h000C, st); if (st !== (RAM | BA)) bad = bad + 1;
      bus_read(13'h0010, st); if (st !== (RAM | BB)) bad = bad + 1;
      bus_read(13'h0014, st); if (st !== (RAM | BC)) bad = bad + 1;
      if (bad) $display("  BASE registers do not read back their 32-bit addresses");
      bus_write(13'h0000, 32'd3);
      cycles = 1;
      bus_read(13'h0004, st);
      while (!st[1]) begin
        bus_read(13'h0004, st);
        cycles = cycles + 2;
      end
      if (st[2]) begin
        $display("  STATUS shows an error, but no request was refused");
        bad = bad + 1;
      end
      repeat (2) @(negedge clk);   // the memory model completes writes after a short delay

      for (i = 0; i < M; i = i + 1)
        for (j = 0; j < P; j = j + 1) begin
          e = i*P + j;
          if ({mem_rd(BC/4 + 2*e + 1), mem_rd(BC/4 + 2*e)} !== C[i][j]) begin
            if (bad < 3) $display("  MISMATCH C[%0d][%0d]: expected %0d, got %0d", i, j, C[i][j],
                                  $signed({mem_rd(BC/4 + 2*e + 1), mem_rd(BC/4 + 2*e)}));
            bad = bad + 1;
          end
        end
      // nothing written beyond C, except the padding of an odd last line
      e = (M*P + 1) / 2 * 4;        // words covered by whole lines
      if (mem_rd(BC/4 + e) !== 32'hdeadbeef) begin
        $display("  memory after C was overwritten");
        bad = bad + 1;
      end
      tests = tests + 1;
      errors = errors + bad;
      if (bad || !quiet)
        $display("DMA %-24s %2dx%2d * %2dx%2d  %4d cycles  %s", name, M, K, K, P, cycles, bad ? "FAIL" : "pass");
    end
  endtask

  // ---- the other registers ----
  localparam CTRL = 13'h0000, STATUS = 13'h0004, DIMS = 13'h0008, ID = 13'h0018, CONFIG = 13'h001C,
             IRQ_EN = 13'h0020, IRQ_PEND = 13'h0024;
  localparam START = 1, START_DMA = 3, STOP = 4;
  localparam ST_DONE = 5'b00010, ST_BAD_SIZE = 5'b01010, ST_STOPPED = 5'b10010;

  task check(input ok, input [8*60-1:0] what);
    if (!ok) begin
      $display("  WRONG: %0s (STATUS %b, irq %b, time %0t)", what, st[4:0], irq, $time);
      errors = errors + 1;
    end
  endtask

  task expect_reg(input [12:0] a, input [31:0] want, input [8*60-1:0] what);
    reg [31:0] got;
    begin
      bus_read(a, got);
      if (got !== want) begin
        $display("  WRONG: %0s: register %h is %h, expected %h", what, a, got, want);
        errors = errors + 1;
      end
    end
  endtask

  task set_dims(input integer M, input integer K, input integer P);
    bus_write(DIMS, (P << 16) | (K << 8) | M);
  endtask

  task test_id;
    begin
      expect_reg(ID, 32'h4D4D_0100, "ID");
      expect_reg(CONFIG, 32'h0700_1000 | N, "CONFIG");
      bus_write(ID, 32'hffffffff);
      bus_write(CONFIG, 32'hffffffff);
      expect_reg(ID, 32'h4D4D_0100, "ID after a write");
      expect_reg(CONFIG, 32'h0700_1000 | N, "CONFIG after a write");
      tests = tests + 1;
      $display("ID and CONFIG checked");
    end
  endtask

  // one job with a size that must be refused; which = 0, 1, 2: v is M, K, P, the others are fine
  task bad_size_job(input integer which, input integer v, input dma);
    integer before, kept;
    begin
      set_dims(which == 0 ? v : 4, which == 1 ? v : 4, which == 2 ? v : 4);
      kept = (v > 31) ? 31 : v;
      expect_reg(DIMS, which == 0 ? (4 << 16) | (4 << 8) | kept :
                       which == 1 ? (4 << 16) | (kept << 8) | 4 :
                                    (kept << 16) | (4 << 8) | 4, "DIMS read back");
      before = requests;
      bus_write(IRQ_PEND, 1);
      bus_write(CTRL, dma ? START_DMA : START);     // returns half a cycle after the start
      check(!busy && done, "a bad size must end at once");
      bus_read(STATUS, st);
      check(st == ST_BAD_SIZE, "STATUS after a bad size");
      expect_reg(IRQ_PEND, 1, "IRQ_PEND after a bad size");
      repeat (20) begin
        @(negedge clk);
        check(!busy, "a refused job must not run");
      end
      check(requests == before, "a refused job must not use the memory");
    end
  endtask

  task test_sizes;
    integer w, v;
    begin
      for (w = 0; w < 3; w = w + 1) begin
        bad_size_job(w, 0, w[0]);
        for (v = 17; v < 256; v = (v < 35) ? v + 1 : v * 2 - 5)
          bad_size_job(w, v, v[0]);
        bad_size_job(w, 255, 1);
      end
      // the next good job clears the error
      quiet = 1;
      run_dma(4, 4, 4, 0, "after bad sizes");
      quiet = 0;
      expect_reg(STATUS, ST_DONE, "STATUS after a good job");
      tests = tests + 1;
      $display("bad sizes refused: 0, 17 to 34 and larger ones, for M, K and P");
    end
  endtask

  task test_irq;
    integer d, before_end, late;
    begin
      set_dims(2, 3, 2);
      expect_reg(IRQ_EN, 0, "IRQ_EN after reset");
      bus_write(IRQ_PEND, 1);
      expect_reg(IRQ_PEND, 0, "IRQ_PEND after a clear");
      // not enabled: pending, but no interrupt
      bus_write(CTRL, START);
      while (busy) @(negedge clk);
      expect_reg(IRQ_PEND, 1, "IRQ_PEND after a job");
      check(!irq, "irq while IRQ_EN = 0");
      // enabled now: a level, so it comes at once
      bus_write(IRQ_EN, 32'hffffffff);
      expect_reg(IRQ_EN, 1, "IRQ_EN");
      check(irq, "irq once IRQ_EN = 1");
      repeat (5) @(negedge clk);
      check(irq, "irq must stay until it is cleared");
      bus_write(IRQ_PEND, 0);                       // writing 0 changes nothing
      check(irq, "irq after writing 0 to IRQ_PEND");
      bus_write(IRQ_PEND, 1);
      check(!irq, "irq after the clear");
      // a job with the interrupt on: irq rises together with done
      bus_write(CTRL, START_DMA);
      while (busy) begin
        check(!irq, "irq while the job runs");
        @(negedge clk);
      end
      check(irq && done, "irq when the job ends");
      // the next start clears it; writes to IRQ_EN work while a job runs
      bus_write(CTRL, START_DMA);
      check(!irq && busy, "irq after the next start");
      bus_write(IRQ_EN, 0);
      while (busy) @(negedge clk);
      check(!irq, "irq with IRQ_EN turned off during the job");
      bus_write(IRQ_EN, 1);
      check(irq, "irq with IRQ_EN turned on after the job");
      // a clear in every cycle around the end of a job: one taken before or together with the
      // end must not lose the interrupt, a later one must clear it
      late = 0;
      for (d = 0; late < 5; d = d + 1) begin
        bus_write(IRQ_PEND, 1);
        bus_write(CTRL, START);
        repeat (d) @(negedge clk);
        sel = 1; we = 1; addr = IRQ_PEND; wdata = 1;
        before_end = busy;                          // busy just before the edge that takes it
        @(negedge clk); sel = 0; we = 0;
        while (busy) @(negedge clk);
        check(irq == before_end, "a clear around the end of a job");
        if (!before_end) late = late + 1;
      end
      bus_write(IRQ_PEND, 1);
      bus_write(IRQ_EN, 0);
      tests = tests + 1;
      $display("interrupt checked: enable, level, clear, and a clear in every cycle around the end");
    end
  endtask

  // stop a job (dma or not) after d cycles, for every d until the job ends by itself
  task test_stop(input dma, input busy_port);
    integer d, before, waited, stops, natural, w;
    begin
      contention = busy_port;
      stops = 0;
      natural = 0;
      quiet = 1;
      bus_write(IRQ_EN, 1);
      for (d = 0; natural < 3; d = d + 1) begin
        for (w = 0; w < 64; w = w + 1) mem_wr(BC/4 + w, 32'hdeadbeef);
        bus_write(13'h000C, RAM | BA);
        bus_write(13'h0010, RAM | BB);
        bus_write(13'h0014, RAM | BC);
        set_dims(3, 5, 3);
        bus_write(CTRL, dma ? START_DMA : START);
        repeat (d) @(negedge clk);
        if (!busy) natural = natural + 1;           // it had ended by itself: a stop is ignored
        bus_write(CTRL, STOP);
        w = busy;                                   // the stop was taken while the job ran
        waited = 0;
        while (busy && waited < 100) begin
          @(negedge clk);
          waited = waited + 1;
        end
        check(waited < 20, "a stop must end the job soon");
        check(!outstanding, "a stopped job must not leave a memory request behind");
        check(irq && done, "a stopped job ends with done and irq");
        bus_read(STATUS, st);
        if (w) begin
          check(st == ST_STOPPED, "STATUS after a stop");
          stops = stops + 1;
        end else
          check(st == ST_DONE, "STATUS: a stop while idle does nothing");
        before = requests;
        repeat (15) @(negedge clk);
        check(!busy && requests == before && !outstanding, "nothing may go on after a stop");
        check(mem_rd(BC/4 + 20) === 32'hdeadbeef, "memory behind C");
        // the next job, with other sizes, works as usual
        if (dma) run_dma(2, 3, 3, 0, "after a stop");
        else     run(2, 3, 3, 0, "after a stop");
        tests = tests - 1;
      end
      bus_write(IRQ_EN, 0);
      bus_write(IRQ_PEND, 1);
      contention = 0;
      quiet = 0;
      tests = tests + 1;
      $display("stopped a %0s job in %0d different cycles%0s", dma ? "DMA" : "compute-only", stops,
               busy_port ? ", with other traffic on the memory port" : "");
    end
  endtask

  initial begin
`ifndef NODUMP
    $dumpfile("tb_matmul_accel.vcd");
    $dumpvars(0, tb_matmul_accel);
`endif
    repeat (2) @(negedge clk);
    rst_n = 1;

    $display("matmul_accel: %0dx%0d array, matrices up to %0dx%0d", N, N, MAX, MAX);
    run(16, 16, 16, 0, "random full size");
    run(16, 16, 16, 1, "worst-case -32768");
    run( 8,  8,  8, 0, "one tile");
    run( 5, 13, 11, 0, "rectangular, partial tiles");
    run(16,  3,  9, 0, "short K");
    run( 1,  1,  1, 2, "1x1");
    run(12, 16,  4, 2, "small values");

    run_dma(16, 16, 16, 0, "random full size");
    run_dma(16, 16, 16, 1, "worst-case -32768");
    run_dma( 8,  8,  8, 0, "one tile");
    run_dma( 5, 13, 11, 0, "odd sizes (odd M*P)");
    run_dma( 1,  1,  1, 2, "1x1");
    run_dma(16,  3,  9, 0, "short K");
    contention = 1;
    run_dma( 7, 16,  9, 0, "other traffic on the port");
    contention = 0;

    // done must clear when a new product starts
    bus_write(13'h0000, 32'd1);
    bus_read(13'h0004, st);
    if (st[1] || !st[0]) begin
      $display("STATUS after start: busy=%0d done=%0d (expected busy=1 done=0)", st[0], st[1]);
      errors = errors + 1;
    end
    while (busy) @(negedge clk);

    // a refused DMA request (m_err, from the SoC's guard) shows in STATUS bit 2; the job still
    // ends with done, and the next start clears the error
    bus_write(13'h0008, (1 << 16) | (1 << 8) | 1);
    bus_write(13'h0000, 32'd3);
    wait (!m_csb);
    @(negedge clk) m_err = 1;
    @(negedge clk) m_err = 0;
    while (busy) @(negedge clk);
    bus_read(13'h0004, st);
    if (st[4:0] !== 5'b00110) begin
      $display("STATUS after a refused request: %b (expected error=1 done=1 busy=0)", st[4:0]);
      errors = errors + 1;
    end
    bus_write(13'h0000, 32'd1);
    bus_read(13'h0004, st);
    if (st[2]) begin
      $display("STATUS after the next start still shows the error");
      errors = errors + 1;
    end
    while (busy) @(negedge clk);
    tests = tests + 1;

    test_id;
    test_sizes;
    test_irq;
    test_stop(1, 0);
    test_stop(1, 1);
    test_stop(0, 0);
    // a start with the stop bit set, while idle: the job runs
    set_dims(2, 2, 2);
    bus_write(CTRL, START | STOP);
    check(busy, "a start with the stop bit set");
    while (busy) @(negedge clk);
    expect_reg(STATUS, ST_DONE, "STATUS after a start with the stop bit set");

    $display("RESULT  : %0s (%0d tests, %0d errors)", errors ? "FAIL" : "PASS", tests, errors);
    $finish;
  end

endmodule
