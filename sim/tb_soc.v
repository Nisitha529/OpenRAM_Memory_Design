// System testbench: run a RISC-V program on the core.
//
//   +define+IDEAL : core with perfect single-cycle memories (reference)
//   default       : riscv_soc (core + L1I + L1D + L2) + DRAM model
//   +define+GL    : the core is the synthesized gate-level netlist (flattened,
//                   so the register file can't be dumped)
//   +define+CLK_HALF=<ns> : half clock period (default 5 ns)
//
// Plusargs:
//   +prog=<file.hex>   program image, one 32-bit word per line (from sw/)
//   +regs=<file>       where to dump the final register file
//   +max_cycles=<n>    timeout
//   +stall=<percent>   IDEAL only: freeze the pipeline in that share of the cycles, at
//                      random (the same cycles in every run), to imitate slow memory
//
// Parameters HART_ID, RESET_PC, MTVEC_RESET and EN_M go to the core (riscv_module.v);
// sim/run.sh sets them with PARAMS="NAME=value ...".
//
// Programs may store up to 8 performance counters at 0x3ff10.. (printed as Perf[n]).
//
// The program stores its result to "tohost" (1 = pass). In cached mode the
// testbench then flushes L1D and L2 and checks that DRAM holds exactly what
// the program stored.
`timescale 1ns/1ps
module tb_soc #(
  parameter [31:0] HART_ID     = 32'd0,
  parameter [31:0] RESET_PC    = 32'd0,
  parameter [31:0] MTVEC_RESET = 32'd0,
  parameter EN_M = 1
);

  localparam MEM_WORDS = 1 << 16;          // 256 KB
  localparam TOHOST    = 32'h0003ff00;
  localparam PERF      = 32'h0003ff10;       // programs may store counters here
  localparam LINE_WORDS = 8;               // 256-bit DRAM line

`ifndef CLK_HALF
  `define CLK_HALF 5
`endif
  reg clk = 1, rst = 1;
  always #(`CLK_HALF) clk = ~clk;

  reg [31:0] image  [0:MEM_WORDS-1];       // program as loaded
  reg [31:0] shadow [0:MEM_WORDS-1];       // what memory should hold now

  reg [1023:0] prog, regs_file;
  integer max_cycles, cycles = 0, i, j, errors = 0, fd;

  // Signals every mode provides
  wire        memwritem, memreadm, freeze;
  wire [31:0] aluresultm, writedatam;
  wire [3:0]  wmaskm;                      // store byte mask (sb / sh / sw)

  // A store writes only the bytes its mask selects
  function [31:0] merge(input [31:0] old, input [31:0] data, input [3:0] mask);
    integer b;
    begin
      for (b = 0; b < 4; b = b + 1)
        merge[b*8 +: 8] = mask[b] ? data[b*8 +: 8] : old[b*8 +: 8];
    end
  endfunction

`ifdef IDEAL
  // ---------------- perfect memory ----------------
  // One memory for instructions and data: an instruction that was just stored can
  // be fetched in the next cycle.
  wire [31:0] pcf, instrf, readdatam;
  reg  [31:0] dmem [0:MEM_WORDS-1];

  // Random stalls from a fixed xorshift sequence
  reg  [31:0] rnd = 32'h2545f491;
  reg         stall_now = 0;
  integer     stall_pct;
  initial if (!$value$plusargs("stall=%d", stall_pct)) stall_pct = 0;
  always @(negedge clk) begin
    rnd = rnd ^ (rnd << 13);
    rnd = rnd ^ (rnd >> 17);
    rnd = rnd ^ (rnd << 5);
    stall_now <= !rst && (rnd[15:0] % 100 < stall_pct);
  end
  assign freeze = stall_now;

  riscv_module
`ifndef GL                                 // a gate-level netlist has no parameters
  #(.HART_ID(HART_ID), .RESET_PC(RESET_PC), .MTVEC_RESET(MTVEC_RESET), .EN_M(EN_M))
`endif
  core (
    .clk(clk), .reset(rst),
    .pcf(pcf), .instrf(instrf),
    .memwritem(memwritem), .aluresultm(aluresultm),
    .writedatam(writedatam), .wmaskm(wmaskm), .readdatam(readdatam),
    .freeze(freeze), .imem_addr(), .memreadm(memreadm),
    .dreq_we(), .dreq_re(), .dreq_addr(), .dreq_wdata(), .dreq_wmask()
  );
  assign instrf    = dmem[pcf[17:2]];
  assign readdatam = dmem[aluresultm[17:2]];
  always @(posedge clk) if (memwritem)
    dmem[aluresultm[17:2]] <= merge(dmem[aluresultm[17:2]], writedatam, wmaskm);
  `define CORE core
`else
  // ---------------- cache hierarchy + DRAM ----------------
  reg          l1d_flush = 0, l2_flush = 0;
  wire         l1d_busy, l2_busy;
  wire         mem_csb, mem_web, mem_stall;
  wire [12:0]  mem_addr;
  wire [255:0] mem_din, mem_dout;

  riscv_soc #(.HART_ID(HART_ID), .RESET_PC(RESET_PC), .MTVEC_RESET(MTVEC_RESET), .EN_M(EN_M)) soc (
    .clk(clk), .rst(rst),
    .l1d_flush(l1d_flush), .l2_flush(l2_flush),
    .l1d_busy(l1d_busy), .l2_busy(l2_busy),
    .mem_csb(mem_csb), .mem_web(mem_web), .mem_addr(mem_addr),
    .mem_din(mem_din), .mem_dout(mem_dout), .mem_stall(mem_stall)
  );

  dram #(.WORD_WIDTH(256), .ADDR_WIDTH(13)) mem (
    .clk(clk), .rst(rst), .csb(mem_csb), .web(mem_web), .addr(mem_addr),
    .din(mem_din), .dout(mem_dout), .stall(mem_stall)
  );

  assign memwritem  = soc.memwritem;
  assign memreadm   = soc.memreadm;
  assign aluresultm = soc.aluresultm;
  assign writedatam = soc.writedatam;
  assign wmaskm     = soc.wmaskm;
  assign freeze     = soc.freeze;
  `define CORE soc.core

  // ---- statistics: every request an L1 sends to L2 is an L1 miss, etc. ----
  integer l1i_miss = 0, l1d_miss = 0, l1d_wb = 0, l2_miss = 0, l2_wb = 0, dma_rd = 0, dma_wr = 0;
  always @(posedge clk) if (!rst) begin
    if (soc.u_arb.i_go)             l1i_miss <= l1i_miss + 1;
    if (soc.u_arb.x_go &&  soc.u_arb.x_web) dma_rd <= dma_rd + 1;
    if (soc.u_arb.x_go && !soc.u_arb.x_web) dma_wr <= dma_wr + 1;
    if (soc.u_arb.d_go &&  soc.u_arb.d_web) l1d_miss <= l1d_miss + 1;
    if (soc.u_arb.d_go && !soc.u_arb.d_web) l1d_wb   <= l1d_wb + 1;
    if (!mem_csb && !mem_stall &&  mem_web) l2_miss  <= l2_miss + 1;
    if (!mem_csb && !mem_stall && !mem_web) l2_wb    <= l2_wb + 1;
  end

  // The accelerator's DMA writes memory too: keep the shadow up to date
  integer dw;
  always @(posedge clk) if (!rst && soc.u_arb.x_go && !soc.u_arb.x_web)
    for (dw = 0; dw < 4; dw = dw + 1)
      shadow[{soc.u_arb.x_addr, dw[1:0]}] <= soc.u_arb.x_din[dw*32 +: 32];
`endif

  // ---- statistics common to both modes ----
  // Counted until the program stores its result. All counters use non-blocking
  // assignments and are read between clock edges, so every simulator prints the
  // same numbers.
  reg        done = 0;                       // the result has been stored ...
  reg [31:0] result;                         // ... and this is its value
  integer loads = 0, stores = 0, frozen = 0;
  always @(posedge clk) if (!rst && !done) begin
    cycles <= cycles + 1;
    if (freeze) frozen <= frozen + 1;
    else begin
      if (memreadm)  loads  <= loads + 1;
      if (memwritem) stores <= stores + 1;
    end
  end

  // ---- watch committed stores: keep the shadow memory, catch tohost ----
  always @(posedge clk) if (!rst && memwritem && !freeze && !done) begin
    if (aluresultm[31:28] != 4'h4)          // not a memory-mapped device
      shadow[aluresultm[17:2]] <= merge(shadow[aluresultm[17:2]], writedatam, wmaskm);
    if (aluresultm == TOHOST) begin
      done   <= 1;
      result <= writedatam;
    end
  end

  initial begin
    if (!$value$plusargs("prog=%s", prog)) begin
      $display("usage: +prog=<file.hex>");
      $finish;
    end
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 500000;

    for (i = 0; i < MEM_WORDS; i = i + 1) image[i] = 32'h0;
    $readmemh(prog, image);
    for (i = 0; i < MEM_WORDS; i = i + 1) shadow[i] = image[i];
`ifdef IDEAL
    for (i = 0; i < MEM_WORDS; i = i + 1) dmem[i] = image[i];
`else
    for (i = 0; i < MEM_WORDS / LINE_WORDS; i = i + 1)
      for (j = 0; j < LINE_WORDS; j = j + 1)
        mem.memory[i][j*32 +: 32] = image[i*LINE_WORDS + j];
`endif

    // reset for two cycles
    #(4*`CLK_HALF - 1); rst = 0;

    while (!done && cycles < max_cycles) @(posedge clk);
    #1;                                      // let the counters settle

    $display("------------------------------------------------------------");
    $display("Program : %0s", prog);
`ifdef IDEAL
    if (stall_pct > 0) $display("Mode    : ideal memories, %0d%% random stalls", stall_pct);
    else               $display("Mode    : ideal memories");
`else
    $display("Mode    : L1I + L1D + L2 + DRAM");
`endif
    if (!done) begin
      $display("TIMEOUT after %0d cycles", cycles);
      errors = errors + 1;
    end else if (result == 1)
      $display("Program : PASS (tohost = 1)");
    else begin
      $display("Program : FAIL at check %0d (tohost = %0d)", result >> 1, result);
      errors = errors + 1;
    end
    $display("Cycles  : %0d  (frozen: %0d)", cycles, frozen);
    for (i = 0; i < 8; i = i + 1)
      if (shadow[PERF/4 + i] !== 32'd0)
        $display("Perf[%0d] : %0d", i, shadow[PERF/4 + i]);
    $display("Loads   : %0d   Stores: %0d", loads, stores);

`ifndef IDEAL
    $display("L1I misses: %0d | L1D misses: %0d, write-backs: %0d | L2 misses: %0d, write-backs: %0d",
             l1i_miss, l1d_miss, l1d_wb, l2_miss, l2_wb);
    if (dma_rd || dma_wr)
      $display("DMA     : %0d line reads, %0d line writes", dma_rd, dma_wr);

    // Flush L1D into L2, then L2 into DRAM, and compare DRAM with the shadow
    @(negedge clk); l1d_flush = 1; @(negedge clk); l1d_flush = 0;
    repeat (2) @(negedge clk);   // busy is registered: let it rise first
    while (l1d_busy) @(negedge clk);
    repeat (20) @(negedge clk);
    @(negedge clk); l2_flush = 1; @(negedge clk); l2_flush = 0;
    repeat (2) @(negedge clk);   // busy is registered: let it rise first
    while (l2_busy) @(negedge clk);
    repeat (20) @(negedge clk);

    j = 0;
    for (i = 0; i < MEM_WORDS; i = i + 1)
      if (mem.memory[i / LINE_WORDS][(i % LINE_WORDS)*32 +: 32] !== shadow[i]) begin
        if (j < 5)
          $display("DRAM MISMATCH at 0x%05h: expected %08h, DRAM has %08h",
                   i*4, shadow[i], mem.memory[i / LINE_WORDS][(i % LINE_WORDS)*32 +: 32]);
        j = j + 1;
      end
    if (j) begin
      $display("DRAM    : %0d words differ after flush", j);
      errors = errors + 1;
    end else
      $display("DRAM    : matches every committed store after L1D + L2 flush");
`endif

`ifndef GL
    if ($value$plusargs("regs=%s", regs_file)) begin
      fd = $fopen(regs_file, "w");
      for (i = 1; i < 32; i = i + 1)
        $fdisplay(fd, "x%0d %08h", i, `CORE.datapath_01.u_rf.rf[i]);
      $fclose(fd);
    end
`endif

    $display("RESULT  : %0s", errors ? "FAIL" : "PASS");
    $display("------------------------------------------------------------");
    $finish;
  end

endmodule
