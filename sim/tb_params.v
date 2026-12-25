// Unit test of the parameters of rtl/core/csr.v and of the legal-instruction list in
// rtl/core/controller.v, at one register width (parameter W: 32 or 64).
// Run both widths with sim/run.sh params.
//
//   csr         every one of the 4096 addresses: does it exist, is it read-only;
//               mip and the pending interrupt (enable bits, MIE, priority, cause in mcause);
//               reset values, the writable bits of each register, a trap and mret with
//               all address bits set, the counters and their high words
//   misa        all 16 combinations of EN_M, EN_A, EN_S, EN_U
//   user mode   a csr with EN_U = 1: MPP, MPRV, TW, mcounteren, the mode across trap and mret,
//               what user mode may read, machine interrupts in user mode
//   controller  all 8 combinations of EN_M, EN_A, EN_S against a list of instructions.
//               The encodings come from the GNU assembler, not from the RTL.
//
// The full core only builds at 32 bits (riscv_module.v). This test keeps the trap
// code honest at 64.
`timescale 1ns/1ps
module tb_params #(parameter W = 32);

  localparam [W-1:0] ONES  = {W{1'b1}};
  localparam [W-1:0] ZERO  = {W{1'b0}};
  localparam [W-1:0] MTVEC = {4'hA, {(W-16){1'b0}}, 12'h5A4};   // top bits set on purpose
  localparam [W-1:0] HART  = 5;

  integer errors = 0, checks = 0;
  integer i, k;

  reg clk = 0, reset = 1;
  always #5 clk = ~clk;

  task same(input [8*40-1:0] what, input [W-1:0] got, input [W-1:0] want);
    begin
      checks = checks + 1;
      if (got !== want) begin
        errors = errors + 1;
        if (errors <= 20) $display("W=%0d %0s: got %h, expected %h", W, what, got, want);
      end
    end
  endtask

  // ---------------- csr ----------------
  reg  [11:0]  raddr = 0, waddr = 0;
  reg          commit_m = 0, retire = 0, we = 0, trap = 0, mret = 0, intr = 0;
  reg          irq_s = 0, irq_t = 0, irq_e = 0;
  wire         irq_valid;
  wire [3:0]   irq_code;
  reg  [W-1:0] wdata = 0, epc = 0, tval = 0;
  reg  [3:0]   cause = 0;
  wire [W-1:0] rdata, mtvec, mepc;
  wire         exists, readonly;

  csr #(.DATA_WIDTH(W), .HART_ID(HART), .MTVEC_RESET(MTVEC)) u_csr (
    .clk(clk), .reset(reset), .raddr(raddr), .rdata(rdata), .exists(exists), .readonly(readonly),
    .commit_m(commit_m), .retire(retire), .we(we), .waddr(waddr), .wdata(wdata),
    .trap(trap), .cause(cause), .epc(epc), .tval(tval), .mret(mret), .mtvec(mtvec), .mepc(mepc),
    .intr(intr), .sret(1'b0), .irq_s_external(1'b0), .mtime(64'd0), .irq_software(irq_s), .irq_timer(irq_t), .irq_external(irq_e), .irq_valid(irq_valid), .irq_code(irq_code)
  );

  function listed(input [11:0] a);
    case (a)
      12'h300, 12'h301, 12'h304, 12'h305, 12'h340, 12'h341, 12'h342, 12'h343, 12'h344,
      12'hB00, 12'hB02, 12'hC00, 12'hC02,
      12'hF11, 12'hF12, 12'hF13, 12'hF14, 12'hF15: listed = 1;
      12'hB80, 12'hB82, 12'hC80, 12'hC82:          listed = (W == 32);   // high words
      default:                                     listed = 0;
    endcase
  endfunction

  task write(input [11:0] a, input [W-1:0] v);
    begin
      @(negedge clk); we = 1; waddr = a; wdata = v;
      @(negedge clk); we = 0;
    end
  endtask

  task reads(input [8*40-1:0] what, input [11:0] a, input [W-1:0] want);
    begin
      raddr = a; #1; same(what, rdata, want);
    end
  endtask

  // all ones, then zero: which bits can be written, and where the fixed ones are
  task writable(input [8*40-1:0] what, input [11:0] a, input [W-1:0] if_ones, input [W-1:0] if_zero);
    begin
      write(a, ONES); reads(what, a, if_ones);
      write(a, ZERO); reads(what, a, if_zero);
    end
  endtask

  // ---------------- user mode (EN_U = 1) ----------------
  reg  [11:0]  u_raddr = 0, u_waddr = 0;
  reg          u_we = 0, u_trap = 0, u_mret = 0, u_irq_t = 0;
  reg  [W-1:0] u_wdata = 0;
  wire [W-1:0] u_rdata;
  wire         u_exists, u_allowed, u_irq_valid;
  wire [1:0]   u_priv;
  csr #(.DATA_WIDTH(W), .EN_U(1)) u_csru (
    .clk(clk), .reset(reset), .raddr(u_raddr), .rdata(u_rdata), .exists(u_exists), .readonly(),
    .commit_m(1'b0), .retire(1'b0), .we(u_we), .waddr(u_waddr), .wdata(u_wdata),
    .trap(u_trap), .cause(4'd8), .epc(ZERO), .tval(ZERO), .mret(u_mret), .mtvec(), .mepc(),
    .intr(1'b0), .sret(1'b0), .irq_s_external(1'b0), .mtime(64'd0), .irq_software(1'b0), .irq_timer(u_irq_t), .irq_external(1'b0), .irq_valid(u_irq_valid),
    .irq_code(), .priv(u_priv), .tw(), .allowed(u_allowed)
  );
  task uwrite(input [11:0] a, input [W-1:0] v);
    begin @(negedge clk); u_we = 1; u_waddr = a; u_wdata = v; @(negedge clk); u_we = 0; end
  endtask
  task ureads(input [8*40-1:0] what, input [11:0] a, input [W-1:0] want);
    begin u_raddr = a; #1; same(what, u_rdata, want); end
  endtask
  task uallowed(input [8*40-1:0] what, input [11:0] a, input want);
    begin u_raddr = a; #1; same(what, u_allowed, want); end
  endtask
  task upulse(input t);              // 1: a trap, 0: mret
    begin @(negedge clk); u_trap = t; u_mret = ~t; @(negedge clk); u_trap = 0; u_mret = 0; end
  endtask

  // ---------------- misa, all combinations ----------------
  wire [W-1:0] misa [0:15];
  genvar g;
  generate
    for (g = 0; g < 16; g = g + 1) begin : g_misa
      csr #(.DATA_WIDTH(W), .EN_M(g & 1), .EN_A((g >> 1) & 1), .EN_S((g >> 2) & 1), .EN_U((g >> 3) & 1)) u (
        .clk(clk), .reset(reset), .raddr(12'h301), .rdata(misa[g]), .exists(), .readonly(),
        .commit_m(1'b0), .retire(1'b0), .we(1'b0), .waddr(12'd0), .wdata(ZERO),
        .trap(1'b0), .cause(4'd0), .epc(ZERO), .tval(ZERO), .mret(1'b0), .mtvec(), .mepc(),
        .intr(1'b0), .sret(1'b0), .irq_s_external(1'b0), .mtime(64'd0), .irq_software(1'b0), .irq_timer(1'b0), .irq_external(1'b0), .irq_valid(), .irq_code()
      );
    end
  endgenerate

  // ---------------- controller, all combinations of M, A, S ----------------
  reg  [31:0] instr = 0;
  wire [7:0]  legal;                          // index {S, A, M}
  generate
    for (g = 0; g < 8; g = g + 1) begin : g_ctl
      controller #(.DATA_WIDTH(W), .EN_M(g & 1), .EN_A((g >> 1) & 1), .EN_S((g >> 2) & 1)) u (
        .clk(clk), .reset(reset), .instr(instr), .validd(1'b1), .ifaultd(1'b0), .ipfaultd(1'b0), .eqe(1'b0), .lte(1'b0), .ltue(1'b0),
        .daddr_mem(1'b1), .daddr_io(1'b0), .csr_ok_e(1'b1), .priv(2'b11), .st_tw(1'b0), .st_tvm(1'b0), .st_tsr(1'b0),
        .flushe(1'b0), .freeze(1'b0), .mdstall(1'b0), .misal_e(1'b0), .tgtmis_e(1'b0),
        .csr_exists_e(1'b1), .csr_ro_e(1'b0), .mule(), .dive(), .resultsrce0(), .resultsrcw(),
        .memwritee(), .memreade(), .memwritem(), .memreadm(), .pcjalsrce(), .pcsrce(), .alusrcae(),
        .alusrcbe(), .regwritem(), .regwritew(), .immsrcd(), .alucontrole(), .funct3e(), .funct3w(),
        .exc_e(), .tvalsel_e(), .redirect(), .trap_m(), .mret_m(), .causem(), .commit_m(), .retire(),
        .csr_we(), .trap_now(), .mret_now(), .irq_valid(1'b0), .irq_code(4'd0), .irq_e(), .intm(),
        .vm_miss(1'b0), .vm_pfault(1'b0), .vm_afault(1'b0), .vm_req(), .vm_store(), .vmstall()
      );
      assign legal[g] = u.legal;
    end
  endgenerate

  // What an instruction needs: the flags as {64-bit, S, A, M}; NONE is never legal
  localparam [4:0] B = 5'b00000, M = 5'b00001, A = 5'b00010, S = 5'b00100,
                   B64 = 5'b01000, M64 = 5'b01001, A64 = 5'b01010, NONE = 5'b10000;
  task check(input [31:0] code, input [4:0] needs, input [8*16-1:0] name);
    reg want;
    begin
      instr = code; #1;
      for (k = 0; k < 8; k = k + 1) begin
        want = !needs[4] && (!needs[3] || W == 64) && ((needs[2:0] & ~k[2:0]) == 0);
        checks = checks + 1;
        if (legal[k] !== want) begin
          errors = errors + 1;
          if (errors <= 20)
            $display("W=%0d %0s (%h) with S,A,M = %b: legal = %b, expected %b", W, name, code, k[2:0], legal[k], want);
        end
      end
    end
  endtask

  reg [W-1:0] big;
  reg [63:0]  c0;
  initial begin
    #12 reset = 0;

    // every address
    for (i = 0; i < 4096; i = i + 1) begin
      raddr = i[11:0]; #1;
      same("exists", exists, listed(i[11:0]));
      same("readonly", readonly, i[11:10] == 2'b11);
      if (!listed(i[11:0])) same("value of a missing CSR", rdata, ZERO);
    end

    // reset values
    reads("mtvec after reset", 12'h305, MTVEC);
    same("mtvec port after reset", mtvec, MTVEC);
    reads("mhartid", 12'hF14, HART);
    reads("mstatus after reset", 12'h300, 'h1800);
    reads("mepc after reset", 12'h341, ZERO);

    // writable bits
    writable("mstatus",  12'h300, 'h1888, 'h1800);
    writable("mie",      12'h304, 'h888, ZERO);
    writable("mtvec",    12'h305, ONES << 2, ZERO);
    writable("mscratch", 12'h340, ONES, ZERO);
    writable("mepc",     12'h341, ONES << 2, ZERO);
    writable("mcause",   12'h342, (ONES << (W-1)) | 'hF, ZERO);   // the interrupt bit is the top bit
    write(12'h342, ~(ONES >> 1));                                 // only the top bit ...
    reads("mcause, interrupt bit alone", 12'h342, ~(ONES >> 1));
    write(12'h342, ONES >> 1);                                    // ... and all but the top bit
    reads("mcause without interrupt bit", 12'h342, 'hF);
    writable("mtval",    12'h343, ONES, ZERO);
    writable("mip",      12'h344, ZERO, ZERO);
    big = {{(W-1){1'b0}}, 1'b1} << ((W == 32) ? W-2 : W-1);       // MXL: 1 (32 bits) or 2 (64)
    writable("misa",     12'h301, big | 'h1101, big | 'h1101);     // RV32IMA by default

    // a trap and mret, all address bits in use
    write(12'h300, 'h8);                                          // MIE = 1
    @(negedge clk); trap = 1; cause = 4'd6; epc = ONES << 2; tval = ONES;
    @(negedge clk); trap = 0;
    reads("mepc after a trap",    12'h341, ONES << 2);
    same("mepc port after a trap", mepc, ONES << 2);
    reads("mtval after a trap",   12'h343, ONES);
    reads("mcause after a trap",  12'h342, 'd6);
    reads("mstatus after a trap", 12'h300, 'h1880);
    @(negedge clk); mret = 1;
    @(negedge clk); mret = 0;
    reads("mstatus after mret",   12'h300, 'h1888);

    // counters: write, carry through all 64 bits, high words
    write(12'hB02, ONES);                                         // minstret, not counting
    if (W == 32) begin
      reads("minstret low",  12'hB02, ONES);
      write(12'hB82, 'h1234_5678);
      reads("minstreth",     12'hB82, 'h1234_5678);
      reads("minstret kept", 12'hB02, ONES);
      commit_m = 1; reads("instret with a commit, low", 12'hC02, ZERO);
                    reads("instreth with a commit",     12'hC82, 'h1234_5679);
      commit_m = 0;
      @(negedge clk); retire = 1; @(negedge clk); retire = 0;
      reads("instret after the carry",  12'hC02, ZERO);
      reads("instreth after the carry", 12'hC82, 'h1234_5679);
      write(12'hB80, 'h55); write(12'hB00, 'hFFFF_FFFE);
      reads("mcycle low", 12'hB00, 'hFFFF_FFFE);
      repeat (2) @(negedge clk);
      reads("cycle after the carry",  12'hC00, ZERO);
      reads("cycleh after the carry", 12'hC80, 'h56);
    end else begin
      reads("minstret, 64 bits", 12'hB02, ONES);
      c0 = 64'h0000_0007_FFFF_FFFE;
      write(12'hB02, c0[W-1:0]);
      write(12'hB82, ONES);                                       // no such CSR: no effect
      reads("minstret kept", 12'hB02, c0[W-1:0]);
      repeat (2) begin @(negedge clk); retire = 1; end
      @(negedge clk); retire = 0;
      reads("instret after the carry", 12'hC02, c0[W-1:0] + 2);
      write(12'hB00, c0[W-1:0]);
      reads("mcycle, 64 bits", 12'hB00, c0[W-1:0]);
      repeat (2) @(negedge clk);
      reads("cycle after the carry", 12'hC00, c0[W-1:0] + 2);
    end

    // mip and the pending interrupt: every input and enable combination. Pending needs
    // the input, its enable bit in mie and mstatus.MIE; external before software before timer.
    for (i = 0; i < 64; i = i + 1) begin
      @(negedge clk);
      {irq_e, irq_s, irq_t} = i[2:0];
      we = 1; waddr = 12'h304; wdata = {i[5], 3'd0, i[4], 3'd0, i[3], 3'd0};   // mie: MEIE MTIE MSIE
      @(negedge clk); waddr = 12'h300; wdata = 'h8;                              // MIE = 1
      @(negedge clk); we = 0;
      @(negedge clk);                                                            // irq_* follow one cycle late
      reads("mip", 12'h344, {irq_e, 3'd0, irq_t, 3'd0, irq_s, 3'd0});
      same("irq_valid", irq_valid, (irq_e & i[5]) | (irq_t & i[4]) | (irq_s & i[3]));
      if (irq_valid)
        same("irq_code", irq_code, (irq_e & i[5]) ? 11 : (irq_s & i[3]) ? 3 : 7);
      write(12'h300, ZERO);                                                      // MIE = 0
      @(negedge clk);
      same("irq_valid with MIE = 0", irq_valid, 0);
    end
    {irq_e, irq_s, irq_t} = 3'b000;
    // a trap marked as an interrupt sets the top bit of mcause
    @(negedge clk); trap = 1; intr = 1; cause = 4'd7;
    @(negedge clk); trap = 0; intr = 0;
    reads("mcause after an interrupt", 12'h342, ~(ONES >> 1) | 'd7);

    // misa: bit 0 A, 8 I, 12 M, 18 S, 20 U
    for (i = 0; i < 16; i = i + 1)
      same("misa", misa[i], big | 'h100 | (i[0] << 12) | (i[1] << 0) | (i[2] << 18) | (i[3] << 20));
    if (W == 32) same("misa for Linux (PRIV-5)", misa[15], 'h4014_1101);

    // user mode: MPP holds 11 or 00, MPRV and TW are stored, mcounteren, the mode itself,
    // what user mode may read, machine interrupts in user mode
    ureads("U: mstatus after reset", 12'h300, 'h1800);
    same("U: machine mode after reset", u_priv == 2'b00, 0);
    u_raddr = 12'h306; #1; same("U: mcounteren exists", u_exists, 1);
    ureads("U: mcounteren after reset", 12'h306, ZERO);
    uwrite(12'h306, ONES);   ureads("U: mcounteren bits", 12'h306, 'h7);
    uwrite(12'h300, 'h0800); ureads("U: MPP 01 becomes 00", 12'h300, ZERO);
    uwrite(12'h300, 'h1000); ureads("U: MPP 10 becomes 00", 12'h300, ZERO);
    uwrite(12'h300, ONES);   ureads("U: mstatus writable bits", 12'h300, 'h221888);
    uwrite(12'h300, 'h20000);                                     // MPRV = 1, MPP = user
    upulse(0);
    same("U: mret enters user mode", u_priv == 2'b00, 1);
    ureads("U: mret clears MPRV, MPP = user", 12'h300, 'h80);
    uallowed("U: no mstatus in user mode", 12'h300, 0);
    uallowed("U: no mcycle in user mode", 12'hB00, 0);
    uallowed("U: cycle with CY", 12'hC00, 1);
    uallowed("U: instret with IR", 12'hC02, 1);
    if (W == 32) begin
      uallowed("U: cycleh with CY", 12'hC80, 1);
      uallowed("U: instreth with IR", 12'hC82, 1);
    end
    uallowed("U: time is not here", 12'hC01, 0);
    uwrite(12'h306, 'h4);                                         // IR only
    uallowed("U: cycle without CY", 12'hC00, 0);
    uallowed("U: instret with IR alone", 12'hC02, 1);
    uwrite(12'h306, ZERO);
    uallowed("U: instret without IR", 12'hC02, 0);
    uwrite(12'h304, 'h80);                                        // MTIE; MIE is 0
    u_irq_t = 1;
    repeat (2) @(negedge clk);
    same("U: machine interrupts always on in user mode", u_irq_valid, 1);
    upulse(1);                                                    // trap from user mode
    same("U: a trap enters machine mode", u_priv == 2'b00, 0);
    ureads("U: MPP = 00 after a trap from user mode", 12'h300, ZERO);
    @(negedge clk);
    same("U: machine mode with MIE = 0: no interrupt", u_irq_valid, 0);
    u_irq_t = 0;
    upulse(1);                                                    // trap from machine mode
    ureads("U: MPP = 11 after a trap from machine mode", 12'h300, 'h1800);
    upulse(0);
    same("U: mret with MPP = 11 stays in machine mode", u_priv == 2'b00, 0);
    ureads("U: MPP = user after that mret", 12'h300, 'h80);

    // legal instructions, from the GNU assembler
    check(32'h00158503, B, "lb");
    check(32'h00259503, B, "lh");
    check(32'h0045a503, B, "lw");
    check(32'h0015c503, B, "lbu");
    check(32'h0025d503, B, "lhu");
    check(32'h00a580a3, B, "sb");
    check(32'h00a59123, B, "sh");
    check(32'h00a5a223, B, "sw");
    check(32'hfff58513, B, "addi");
    check(32'h0055a513, B, "slti");
    check(32'h0055b513, B, "sltiu");
    check(32'h0055c513, B, "xori");
    check(32'h0055e513, B, "ori");
    check(32'h0055f513, B, "andi");
    check(32'h01f59513, B, "slli");
    check(32'h01f5d513, B, "srli");
    check(32'h41f5d513, B, "srai");
    check(32'h00c58533, B, "add");
    check(32'h40c58533, B, "sub");
    check(32'h00c59533, B, "sll");
    check(32'h00c5a533, B, "slt");
    check(32'h00c5b533, B, "sltu");
    check(32'h00c5c533, B, "xor");
    check(32'h00c5d533, B, "srl");
    check(32'h40c5d533, B, "sra");
    check(32'h00c5e533, B, "or");
    check(32'h00c5f533, B, "and");
    check(32'h12345537, B, "lui");
    check(32'h12345517, B, "auipc");
    check(32'h008000ef, B, "jal");
    check(32'h004500e7, B, "jalr");
    check(32'h00b50463, B, "beq");
    check(32'h00b51463, B, "bne");
    check(32'h00b54463, B, "blt");
    check(32'h00b55463, B, "bge");
    check(32'h00b56463, B, "bltu");
    check(32'h00b57463, B, "bgeu");
    check(32'h0ff0000f, B, "fence");
    check(32'h0000100f, B, "fence.i");
    check(32'h00000073, B, "ecall");
    check(32'h00100073, B, "ebreak");
    check(32'h30200073, B, "mret");
    check(32'h10500073, B, "wfi");
    check(32'h34059573, B, "csrrw");
    check(32'h3405a573, B, "csrrs");
    check(32'h3405b573, B, "csrrc");
    check(32'h3402d573, B, "csrrwi");
    check(32'h3402e573, B, "csrrsi");
    check(32'h3402f573, B, "csrrci");
    check(32'h02c58533, M, "mul");
    check(32'h02c59533, M, "mulh");
    check(32'h02c5a533, M, "mulhsu");
    check(32'h02c5b533, M, "mulhu");
    check(32'h02c5c533, M, "div");
    check(32'h02c5d533, M, "divu");
    check(32'h02c5e533, M, "rem");
    check(32'h02c5f533, M, "remu");
    check(32'h1005a52f, A, "lr.w");
    check(32'h18c5a52f, A, "sc.w");
    check(32'h0cc5a52f, A, "amoswap.w.aq");
    check(32'h02c5a52f, A, "amoadd.w.rl");
    check(32'h26c5a52f, A, "amoxor.w.aqrl");
    check(32'h60c5a52f, A, "amoand.w");
    check(32'h40c5a52f, A, "amoor.w");
    check(32'h80c5a52f, A, "amomin.w");
    check(32'ha0c5a52f, A, "amomax.w");
    check(32'hc0c5a52f, A, "amominu.w");
    check(32'he0c5a52f, A, "amomaxu.w");
    check(32'h10200073, S, "sret");
    check(32'h12000073, S, "sfence.vma");
    check(32'h12b50073, S, "sfence.vma");
    check(32'h0085b503, B64, "ld");
    check(32'h0045e503, B64, "lwu");
    check(32'h00a5b423, B64, "sd");
    check(32'h02059513, B64, "slli");
    check(32'h03f5d513, B64, "srli");
    check(32'h43f5d513, B64, "srai");
    check(32'h0055851b, B64, "addiw");
    check(32'h01f5951b, B64, "slliw");
    check(32'h01f5d51b, B64, "srliw");
    check(32'h41f5d51b, B64, "sraiw");
    check(32'h00c5853b, B64, "addw");
    check(32'h40c5853b, B64, "subw");
    check(32'h00c5953b, B64, "sllw");
    check(32'h00c5d53b, B64, "srlw");
    check(32'h40c5d53b, B64, "sraw");
    check(32'h02c5853b, M64, "mulw");
    check(32'h02c5c53b, M64, "divw");
    check(32'h02c5d53b, M64, "divuw");
    check(32'h02c5e53b, M64, "remw");
    check(32'h02c5f53b, M64, "remuw");
    check(32'h1005b52f, A64, "lr.d");
    check(32'h18c5b52f, A64, "sc.d");
    check(32'h00c5b52f, A64, "amoadd.d");
    check(32'he0c5b52f, A64, "amomaxu.d");

    // encodings that are illegal whatever the parameters
    check(32'h00000000, NONE, "all zeros");
    check(32'hffffffff, NONE, "all ones");
    check(32'h00010001, NONE, "compressed nop");
    check(32'h0045f503, NONE, "load, funct3 7");
    check(32'h00a5c223, NONE, "store, funct3 4");
    check(32'h0045a507, NONE, "flw");
    check(32'h04059513, NONE, "slli, bit 26");
    check(32'h4205951b, NONE, "slliw, bit 25");
    check(32'h0205951b, NONE, "slliw by 32");
    check(32'h40c59533, NONE, "sll, funct7 32");
    check(32'h04c58533, NONE, "add, funct7 2");
    check(32'h00c5a53b, NONE, "OP-32, funct3 2");
    check(32'h02c5953b, NONE, "OP-32 M, funct3 1");
    check(32'h00b52463, NONE, "branch, funct3 2");
    check(32'h004510e7, NONE, "jalr, funct3 1");
    check(32'h0000200f, NONE, "fence, funct3 2");
    check(32'h10c5a52f, NONE, "lr.w with rs2");
    check(32'h28c5a52f, NONE, "AMO, funct5 5");
    check(32'h00c5852f, NONE, "AMO, funct3 0");
    check(32'h00200073, NONE, "uret");
    check(32'h7b200073, NONE, "dret");
    check(32'h3405c573, NONE, "system, funct3 4");
    check(32'h12b500f3, NONE, "sfence.vma, rd 1");

    if (errors == 0) $display("PASS    : parameters at %0d bits, %0d checks", W, checks);
    else             $display("FAIL    : parameters at %0d bits, %0d of %0d checks", W, errors, checks);
    $finish;
  end

endmodule
