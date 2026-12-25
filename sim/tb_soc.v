// System testbench: run a RISC-V program on the core.
//
//   +define+IDEAL : core with perfect single-cycle memories (reference)
//   default       : riscv_soc (core + L1I + L1D + L2) + DRAM model
//   +define+GL    : the core is the synthesized gate-level netlist (flattened,
//                   so the register file can't be dumped)
//   +define+CLK_HALF=<ns> : half clock period (default 5 ns)
//   +define+MEM_BITS=<n>  : RAM the testbench models: 2^n bytes from 0x8000_0000 (default
//                   18, 256 KB, which the test programs use; 26 models all 64 MB). The SoC
//                   always decodes 64 MB; beyond the model the addresses wrap around
//
// Plusargs:
//   +prog=<file.hex>   program image, one 32-bit word per line (from sw/)
//   +regs=<file>       where to dump the final register file
//   +max_cycles=<n>    timeout
//   +stall=<percent>   IDEAL only: freeze the pipeline in that share of the cycles, at
//                      random (the same cycles in every run), to imitate slow memory
//
//   +trace=<file>      write every finished or trapping instruction, in the format of Spike's
//                      logs (needs EN_TRACE=1; sim/run.sh spike compares it with Spike)
//   +uart_rx=<file>    type the bytes of this file into the UART, one after the other, as soon
//                      as the program enables the UART's receive interrupt (IER bit 0)
//
// The UART's output is printed line by line ("UART    : ..."); the bits on its tx pin are
// not decoded, the testbench takes each character as it starts (tb_uart.v tests the pins).
// Characters sent in loopback mode never reach the pin and are not printed.
//
// Parameters HART_ID, RESET_PC, MTVEC_RESET, EN_M, EN_A, EN_U, EN_S and EN_TRACE go to the core (riscv_module.v);
// sim/run.sh sets them with PARAMS="NAME=value ...".
//
// Programs may store up to 8 performance counters at 0x8003_ff10.. (printed as Perf[n]).
//
// The program stores its result to "tohost" (1 = pass). In cached mode the
// testbench then flushes L1D and L2 and checks that DRAM holds exactly what
// the program stored.
`timescale 1ns/1ps
module tb_soc #(
  parameter [31:0] HART_ID     = 32'd0,
  parameter [31:0] RESET_PC    = 32'h8000_0000,
  parameter [31:0] MTVEC_RESET = 32'h8000_0000,
  parameter EN_M = 1,
  parameter EN_A = 1,
  parameter EN_U = 1,
  parameter EN_S = 1,
  parameter EN_TRACE = 0
);

`ifndef MEM_BITS
  `define MEM_BITS 18
`endif
  localparam MEM_BITS  = `MEM_BITS;        // RAM modelled here: 2^MEM_BITS bytes
  localparam MEM_WORDS = 1 << (MEM_BITS - 2);
  localparam RAM_BASE  = 32'h8000_0000;
  localparam TOHOST    = 32'h8003_ff00;
  localparam PERF      = 32'h8003_ff10;       // programs may store counters here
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
  wire        uart_tx;
  reg         uart_rx = 1'b1;
  // what the address map says about the memory-stage address: the physical one (the core's
  // pa_m; aluresultm is virtual once paging is on). A gate-level netlist has only aluresultm.
  wire [31:0] paddrm;
  wire        dreq_re_w, dreq_we_w;          // the core's data request, in every mode
  wire [31:0] dreq_addr_w;
  wire        m_ram, m_rom, m_clint, m_plic, m_uart, m_accel, m_sys, m_dev;
  addr_map u_mmap (.addr(paddrm), .ram(m_ram), .rom(m_rom), .clint(m_clint), .plic(m_plic), .uart(m_uart),
                   .accel(m_accel), .sysctl(m_sys), .dev(m_dev));

  // Trace port of the core (rtl/core/trace.v)
  wire        trace_valid, trace_trap, trace_interrupt, trace_load, trace_store;
  wire [31:0] trace_pc, trace_insn, trace_tval, trace_rd_data, trace_addr, trace_store_data;
  wire [4:0]  trace_rd;
  wire [3:0]  trace_cause, trace_mask;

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
  // be fetched in the next cycle. Data accesses come from the core's request port, like
  // in the SoC: the request (dreq_*) is taken at a clock edge without freeze, the next
  // cycle reads at its address and writes at the end, unless frozen. So the page-table
  // walker's reads and the physical addresses reach the memory as they reach the caches.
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
  #(.HART_ID(HART_ID), .RESET_PC(RESET_PC), .MTVEC_RESET(MTVEC_RESET), .EN_M(EN_M), .EN_A(EN_A), .EN_U(EN_U), .EN_S(EN_S), .EN_TRACE(EN_TRACE))
`endif
  core (
    .clk(clk), .reset(rst),
    .pcf(pcf), .instrf(instrf),
    .memwritem(memwritem), .aluresultm(aluresultm),
    .writedatam(writedatam), .wmaskm(wmaskm), .readdatam(readdatam),
    .freeze(freeze), .imem_addr(), .memreadm(memreadm),
    .dreq_we(dreq_we), .dreq_re(dreq_re), .dreq_addr(dreq_addr), .dreq_wdata(dreq_wdata), .dreq_wmask(dreq_wmask)
`ifndef GL
    , .fencei(), .irq_software(clint_msip), .irq_timer(clint_mtip), .irq_external(plic_meip), .irq_s_external(plic_seip), .mtime(clint_mtime)
    , .ifault(~f_ram & ~f_rom), .daddr_mem(d_ram), .daddr_io(d_dev)
    , .trace_interrupt(trace_interrupt)
`endif
`ifndef GL
    , .trace_valid(trace_valid), .trace_pc(trace_pc), .trace_insn(trace_insn), .trace_trap(trace_trap), .trace_cause(trace_cause),
    .trace_tval(trace_tval), .trace_rd(trace_rd), .trace_rd_data(trace_rd_data), .trace_load(trace_load),
    .trace_store(trace_store), .trace_addr(trace_addr), .trace_mask(trace_mask), .trace_store_data(trace_store_data)
`endif
  );
  // The SoC's address map and its CLINT, PLIC and UART (devices.v), used as in the SoC:
  // an access reaches a device when it enters the memory stage, so exactly once. The
  // accelerator and SYSCTRL need the caches; here they read as 0.
  wire        dreq_we, dreq_re;
  wire [31:0] dreq_addr, dreq_wdata;
  wire [3:0]  dreq_wmask;
  wire        f_ram, f_rom, d_ram, d_dev, d_accel, d_sys, d_rom;
  wire [5:0]  f_other;
  wire [2:0]  d_other;
  addr_map u_fmap (.addr(pcf), .ram(f_ram), .rom(f_rom), .clint(f_other[0]), .plic(f_other[1]), .uart(f_other[2]),
                   .accel(f_other[3]), .sysctl(f_other[4]), .dev(f_other[5]));
  addr_map u_dmap (.addr(dreq_addr), .ram(d_ram), .rom(d_rom), .clint(d_other[0]), .plic(d_other[1]), .uart(d_other[2]),
                   .accel(d_accel), .sysctl(d_sys), .dev(d_dev));
  // the data request being served (taken at the last edge without freeze)
  reg         q_we = 1'b0, q_ram = 1'b0, q_rom = 1'b0;
  reg  [31:0] q_addr = 32'd0, q_wdata = 32'd0;
  reg  [3:0]  q_wmask = 4'd0;
  always @(posedge clk) if (rst) begin
    q_we <= 1'b0; q_ram <= 1'b0; q_rom <= 1'b0;
  end else if (!freeze) begin
    q_we <= dreq_we; q_addr <= dreq_addr; q_wdata <= dreq_wdata; q_wmask <= dreq_wmask;
    q_ram <= (dreq_we | dreq_re) & d_ram;
    q_rom <= dreq_re & d_rom;
  end
  // the boot ROM: read at once here, like the memory (fetch and load)
  wire [31:0] rom_f, rom_d;
  bootrom u_rom_f (.clk(clk), .faddr(10'd0), .fdata(), .daddr(pcf[11:2]), .ddata(rom_f));
  bootrom u_rom_d (.clk(clk), .faddr(10'd0), .fdata(), .daddr(q_addr[11:2]), .ddata(rom_d));
  wire        clint_msip, clint_mtip, plic_meip, plic_seip;
  wire [63:0] clint_mtime;
  wire [31:0] dev_rdata;
  reg         rd_dev = 1'b0;                 // the last device read went to devices.v
  devices u_dev (
    .clk(clk), .reset(rst), .req((dreq_we | dreq_re) & d_dev & ~d_accel & ~d_sys & ~d_rom & ~freeze),
    .we(dreq_we), .addr(dreq_addr), .wdata(dreq_wdata), .rdata(dev_rdata), .accel_irq(1'b0),
    .msip(clint_msip), .mtip(clint_mtip), .meip(plic_meip), .seip(plic_seip), .mtime(clint_mtime),
    .uart_tx(uart_tx), .uart_rx(uart_rx)
  );
  always @(posedge clk) if ((dreq_we | dreq_re) && d_dev && !dreq_we && !freeze) rd_dev <= ~d_accel & ~d_sys & ~d_rom;
  assign instrf    = f_rom ? rom_f : dmem[pcf[MEM_BITS-1:2]];
  assign readdatam = q_ram ? dmem[q_addr[MEM_BITS-1:2]] : q_rom ? rom_d : (rd_dev ? dev_rdata : 32'd0);
  always @(posedge clk) if (q_we && q_ram && !freeze)
    dmem[q_addr[MEM_BITS-1:2]] <= merge(dmem[q_addr[MEM_BITS-1:2]], q_wdata, q_wmask);
  `define CORE core
  `define UART u_dev.u_uart
`else
  // ---------------- cache hierarchy + DRAM ----------------
  reg          l1d_flush = 0, l2_flush = 0;
  wire         l1d_busy, l2_busy;
  wire         mem_csb, mem_web, mem_stall;
  wire [20:0]  mem_addr;
  wire [255:0] mem_din, mem_dout;

  riscv_soc #(.HART_ID(HART_ID), .RESET_PC(RESET_PC), .MTVEC_RESET(MTVEC_RESET), .EN_M(EN_M), .EN_A(EN_A), .EN_U(EN_U), .EN_S(EN_S), .EN_TRACE(EN_TRACE)) soc (
    .clk(clk), .rst(rst),
    .l1d_flush(l1d_flush), .l2_flush(l2_flush),
    .l1d_busy(l1d_busy), .l2_busy(l2_busy),
    .mem_csb(mem_csb), .mem_web(mem_web), .mem_addr(mem_addr),
    .mem_din(mem_din), .mem_dout(mem_dout), .mem_stall(mem_stall),
    .uart_tx(uart_tx), .uart_rx(uart_rx)
  );

  dram #(.WORD_WIDTH(256), .ADDR_WIDTH(MEM_BITS - 5)) mem (
    .clk(clk), .rst(rst), .csb(mem_csb), .web(mem_web), .addr(mem_addr[MEM_BITS-6:0]),
    .din(mem_din), .dout(mem_dout), .stall(mem_stall)
  );

  assign memwritem  = soc.memwritem;
  assign memreadm   = soc.memreadm;
  assign aluresultm = soc.aluresultm;
  assign writedatam = soc.writedatam;
  assign wmaskm     = soc.wmaskm;
  assign freeze     = soc.freeze;
  assign trace_valid      = soc.trace_valid;
  assign trace_pc         = soc.trace_pc;
  assign trace_insn       = soc.trace_insn;
  assign trace_trap       = soc.trace_trap;
  assign trace_interrupt  = soc.trace_interrupt;
  assign trace_cause      = soc.trace_cause;
  assign trace_tval       = soc.trace_tval;
  assign trace_rd         = soc.trace_rd;
  assign trace_rd_data    = soc.trace_rd_data;
  assign trace_load       = soc.trace_load;
  assign trace_store      = soc.trace_store;
  assign trace_addr       = soc.trace_addr;
  assign trace_mask       = soc.trace_mask;
  assign trace_store_data = soc.trace_store_data;
  `define CORE soc.core
  `define UART soc.u_dev.u_uart
`endif
`ifdef GL
  assign paddrm = aluresultm;
`else
  assign paddrm = `CORE.pa_m;
`endif
  assign dreq_re_w   = `CORE.dreq_re;
  assign dreq_we_w   = `CORE.dreq_we;
  assign dreq_addr_w = `CORE.dreq_addr;
`ifndef IDEAL

  // ---- statistics: every request an L1 sends to L2 is an L1 miss, etc. ----
  integer l1i_miss = 0, l1d_miss = 0, l1d_wb = 0, l2_miss = 0, l2_wb = 0, dma_rd = 0, dma_wr = 0;
  // The L1D is write-through: until the program ends, every store it takes reaches the L2
  // exactly once, so writes to the L2 must equal stores committed to memory. A store
  // request that escaped from a trapping or interrupted instruction would break this.
  integer l2_writes = 0, mem_stores = 0;
  always @(posedge clk) if (!rst && !done) begin
    if (soc.u_arb.d_go && !soc.u_arb.d_web) l2_writes <= l2_writes + 1;
    if (memwritem && !freeze && m_ram)
      mem_stores <= mem_stores + 1;
  end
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
      shadow[{soc.u_arb.x_addr[MEM_BITS-5:0], dw[1:0]}] <= soc.u_arb.x_din[dw*32 +: 32];
`endif

  // ---- no data request may go where nothing is (rule 3: a faulting access never leaves the
  // core; the page-table walker checks its entry addresses too). An L1D-only path would not
  // notice such a request, so the testbench does.
  wire dreq_ram, dreq_dev;
  addr_map u_qmap (.addr(dreq_addr_w), .ram(dreq_ram), .rom(), .clint(), .plic(), .uart(), .accel(), .sysctl(), .dev(dreq_dev));
  reg  empty_req = 1'b0;
  always @(posedge clk) if (!rst && !freeze && (dreq_re_w | dreq_we_w) && !dreq_ram && !dreq_dev && !empty_req) begin
    empty_req <= 1'b1;
    $display("EMPTY   : a data request to %h, where nothing is (cycle %0d)", dreq_addr_w, cycles);
  end

  // ---- trace file ----
  // The format of Spike's logs, so that both can be read side by side:
  //   core   0: 3 <pc> (<instruction>) x<rd> <value> mem <address> <stored value>
  // with one "mem" for a load or a store, and two for an amo*.w: the read, then the write.
  // An access that did not go to RAM (a device or the boot ROM; its physical address told)
  // ends with " io": Spike has plain memory or its own ROM there, so compare_trace.py does
  // not compare what it read. The mark is taken from the memory stage at the same edge as
  // the trace module takes its record.
  reg io_w = 1'b0;
  always @(posedge clk) if (!freeze) io_w <= (memreadm | memwritem) & ~m_ram;
  //   core   0: exception trap_<name>, epc <pc>    and the next line:  tval <value>
  // The last record is the store to tohost.
  integer        trace_fd = 0;
  reg            trace_end = 0;
  reg [1023:0]   trace_file;
  initial if ($value$plusargs("trace=%s", trace_file)) begin
    if (EN_TRACE == 0) begin
      $display("+trace needs a core with EN_TRACE=1");
      $finish;
    end
    trace_fd = $fopen(trace_file, "w");
  end

  always @(posedge clk) if (!rst && trace_fd != 0 && trace_valid && !trace_end) begin
    if (trace_trap && trace_interrupt) begin
      $fwrite(trace_fd, "core   0: interrupt ");
      case (trace_cause)
        4'd3:    $fwrite(trace_fd, "machine_software");
        4'd7:    $fwrite(trace_fd, "machine_timer");
        4'd11:   $fwrite(trace_fd, "machine_external");
        default: $fwrite(trace_fd, "cause_%0d", trace_cause);
      endcase
      $fdisplay(trace_fd, ", epc 0x%08h", trace_pc);
    end else if (trace_trap) begin
      $fwrite(trace_fd, "core   0: exception trap_");
      case (trace_cause)
        4'd0:  $fwrite(trace_fd, "instruction_address_misaligned");
        4'd1:  $fwrite(trace_fd, "instruction_access_fault");
        4'd2:  $fwrite(trace_fd, "illegal_instruction");
        4'd3:  $fwrite(trace_fd, "breakpoint");
        4'd4:  $fwrite(trace_fd, "load_address_misaligned");
        4'd5:  $fwrite(trace_fd, "load_access_fault");
        4'd6:  $fwrite(trace_fd, "store_address_misaligned");
        4'd7:  $fwrite(trace_fd, "store_access_fault");
        4'd8:  $fwrite(trace_fd, "user_ecall");
        4'd9:  $fwrite(trace_fd, "supervisor_ecall");
        4'd11: $fwrite(trace_fd, "machine_ecall");
        4'd12: $fwrite(trace_fd, "instruction_page_fault");
        4'd13: $fwrite(trace_fd, "load_page_fault");
        4'd15: $fwrite(trace_fd, "store_page_fault");
        default: $fwrite(trace_fd, "cause_%0d", trace_cause);
      endcase
      $fdisplay(trace_fd, ", epc 0x%08h", trace_pc);
      $fdisplay(trace_fd, "core   0:           tval 0x%08h", trace_tval);
    end else begin
      $fwrite(trace_fd, "core   0: 3 0x%08h (0x%08h)", trace_pc, trace_insn);
      if (trace_rd != 0) $fwrite(trace_fd, " x%0d 0x%08h", trace_rd, trace_rd_data);
      if (trace_load)  $fwrite(trace_fd, " mem 0x%08h", trace_addr);
      if (trace_store) $fwrite(trace_fd, " mem 0x%08h", trace_addr);
      if (trace_store)
        case (trace_mask)
          4'b1111: $fwrite(trace_fd, " 0x%08h", trace_store_data);
          4'b0011: $fwrite(trace_fd, " 0x%04h", trace_store_data[15:0]);
          4'b1100: $fwrite(trace_fd, " 0x%04h", trace_store_data[31:16]);
          4'b0001: $fwrite(trace_fd, " 0x%02h", trace_store_data[7:0]);
          4'b0010: $fwrite(trace_fd, " 0x%02h", trace_store_data[15:8]);
          4'b0100: $fwrite(trace_fd, " 0x%02h", trace_store_data[23:16]);
          4'b1000: $fwrite(trace_fd, " 0x%02h", trace_store_data[31:24]);
          default: $fwrite(trace_fd, " bad byte mask %b", trace_mask);
        endcase
      if ((trace_load || trace_store) && io_w) $fwrite(trace_fd, " io");
      $fdisplay(trace_fd, "");
      if (trace_store && trace_addr == TOHOST) trace_end <= 1;
    end
  end

  // ---- UART console: print what the program sends, type what +uart_rx holds ----
  integer   uart_sent = 0, uart_typed = 0, ulen = 0, uk;
  reg [7:0] uline [0:255];
  reg       uart_closed = 1'b0;            // the result is reported: ignore what comes later
  task uart_flush;
    begin
      $write("UART    : ");
      for (uk = 0; uk < ulen; uk = uk + 1) $write("%c", uline[uk]);
      $write("\n");
      ulen = 0;
    end
  endtask
  always @(posedge clk) if (!rst && `UART.tx_pop_ok && !`UART.loop && !uart_closed) begin   // loopback stays inside
    uart_sent = uart_sent + 1;
    if (`UART.tx_pop_data == 8'h0a) uart_flush;
    else if (`UART.tx_pop_data != 8'h0d && ulen < 256) begin
      uline[ulen] = `UART.tx_pop_data;
      ulen = ulen + 1;
    end
  end

  // 8 data bits, no parity, one stop bit, at the rate the program set (16 x divisor cycles
  // per bit), with one bit of rest between characters
  task uart_type(input [7:0] c);
    integer b, bit_cycles;
    begin
      bit_cycles = 16 * {`UART.dlm, `UART.dll};
      uart_rx = 1'b0;
      repeat (bit_cycles) @(posedge clk);
      for (b = 0; b < 8; b = b + 1) begin
        uart_rx = c[b];
        repeat (bit_cycles) @(posedge clk);
      end
      uart_rx = 1'b1;
      repeat (2 * bit_cycles) @(posedge clk);
      uart_typed = uart_typed + 1;
    end
  endtask
  reg [1023:0] uart_rx_file;
  integer      urx_fd = 0, urx_c;
  initial if ($value$plusargs("uart_rx=%s", uart_rx_file)) begin
    urx_fd = $fopen(uart_rx_file, "r");
    if (urx_fd == 0) begin
      $display("cannot open +uart_rx=%0s", uart_rx_file);
      $finish;
    end
    wait (!rst && `UART.ier[0]);                // the program listens
    urx_c = $fgetc(urx_fd);
    while (urx_c >= 0) begin
      uart_type(urx_c[7:0]);
      urx_c = $fgetc(urx_fd);
    end
    $fclose(urx_fd);
  end

  // ---- statistics common to both modes ----
  // Counted until the program stores its result. All counters use non-blocking
  // assignments and are read between clock edges, so every simulator prints the
  // same numbers.
  reg        done = 0;                       // the result has been stored ...
  reg [31:0] result;                         // ... and this is its value
  integer loads = 0, stores = 0, frozen = 0, interrupts = 0;
  // How long an enabled interrupt waits before it is taken, in cycles when no cache has
  // frozen the pipeline: rule 4 takes it on the next instruction, and rule 6 cancels a
  // divide in the way, so this stays short.
  integer irq_wait = 0, irq_wait_max = 0;
  always @(posedge clk) if (!rst && !done) begin
    cycles <= cycles + 1;
    if (freeze) frozen <= frozen + 1;
`ifndef GL
    if (`CORE.datapath_01.u_csr.trap && `CORE.datapath_01.u_csr.intr) interrupts <= interrupts + 1;
    if (!`CORE.datapath_01.u_csr.irq_valid || (`CORE.datapath_01.u_csr.trap && `CORE.datapath_01.u_csr.intr))
      irq_wait <= 0;
    else if (!freeze)
      irq_wait <= irq_wait + 1;
    if (irq_wait > irq_wait_max) irq_wait_max <= irq_wait;
`endif
    else begin
      if (memreadm)  loads  <= loads + 1;
      if (memwritem) stores <= stores + 1;
    end
  end

  // ---- watch committed stores: keep the shadow memory, catch tohost ----
  always @(posedge clk) if (!rst && memwritem && !freeze && !done) begin
    if (m_ram)                                                        // not a device
      shadow[paddrm[MEM_BITS-1:2]] <= merge(shadow[paddrm[MEM_BITS-1:2]], writedatam, wmaskm);
    if (paddrm == TOHOST) begin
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
    // the record of the last store appears one stage after the store
    if (trace_fd != 0) begin
      for (i = 0; done && !trace_end && i < 1000; i = i + 1) @(posedge clk);
      $fclose(trace_fd);
      trace_fd = 0;
    end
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
      if (shadow[(PERF - RAM_BASE)/4 + i] !== 32'd0)
        $display("Perf[%0d] : %0d", i, shadow[(PERF - RAM_BASE)/4 + i]);
    $display("Loads   : %0d   Stores: %0d", loads, stores);
    if (ulen) uart_flush;
    uart_closed = 1'b1;
    if (uart_sent || uart_typed) $display("Console : %0d characters sent, %0d typed", uart_sent, uart_typed);
    if (interrupts) $display("Interrupts: %0d (the longest wait: %0d cycles, cache stalls not counted)", interrupts, irq_wait_max);
    if (irq_wait_max > 8) begin
      $display("INTERRUPT: an enabled interrupt waited %0d cycles (more than 8)", irq_wait_max);
      errors = errors + 1;
    end
    if (empty_req) errors = errors + 1;

`ifndef IDEAL
    $display("L1I misses: %0d | L1D misses: %0d, writes to L2: %0d | L2 misses: %0d, write-backs: %0d",
             l1i_miss, l1d_miss, l1d_wb, l2_miss, l2_wb);
    if (l2_writes != mem_stores) begin
      $display("STORES  : %0d stores committed, but %0d writes reached the L2", mem_stores, l2_writes);
      errors = errors + 1;
    end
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
          $display("DRAM MISMATCH at 0x%08h: expected %08h, DRAM has %08h",
                   RAM_BASE + i*4, shadow[i], mem.memory[i / LINE_WORDS][(i % LINE_WORDS)*32 +: 32]);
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
