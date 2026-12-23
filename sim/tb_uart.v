// tb_uart.v - unit test of rtl/soc/uart16550.v (sim/run.sh uart).
// The testbench talks to the registers like a program, decodes the serial output bit by bit
// with its own receiver, and drives the serial input with its own transmitter, both in the
// line format set in LCR. It checks reset values, every register, five line formats, the
// divisor, both FIFOs with overrun, parity and framing errors, break in both directions,
// all interrupt rules with their priority, the FIFOs switched off, loopback, and the FIFO
// reset bits.
`timescale 1ns/1ps
module tb_uart;
  reg clk = 1'b0;
  always #5 clk = ~clk;
  reg        reset = 1'b1;
  reg        we = 1'b0, re = 1'b0;
  reg  [2:0] addr = 3'd0;
  reg  [7:0] wdata = 8'd0;
  wire [7:0] rdata;
  wire       irq, tx;
  reg        rx = 1'b1;

  uart16550 dut (.clk(clk), .reset(reset), .we(we), .re(re), .addr(addr), .wdata(wdata),
                 .rdata(rdata), .irq(irq), .tx(tx), .rx(rx));

  localparam RBR = 3'd0, IER = 3'd1, IIR = 3'd2, FCR = 3'd2, LCR = 3'd3, MCR = 3'd4,
             LSR = 3'd5, MSR = 3'd6, SCR = 3'd7;

  integer errors = 0, checks = 0;
  task check(input [8*80-1:0] what, input [31:0] got, input [31:0] exp);
    begin
      checks = checks + 1;
      if (got !== exp) begin
        errors = errors + 1;
        $display("FAIL    : %0s: got %h, expected %h", what, got, exp);
      end
    end
  endtask

  // ---- bus: one access per call, like the SoC ----
  task wr(input [2:0] a, input [7:0] d);
    begin
      @(negedge clk); we = 1'b1; addr = a; wdata = d;
      @(negedge clk); we = 1'b0;
    end
  endtask
  reg [7:0] r;
  task rd(input [2:0] a);
    begin
      @(negedge clk); re = 1'b1; addr = a;
      #1 r = rdata;                       // the value before the edge, as the SoC captures it
      @(negedge clk); re = 1'b0;
    end
  endtask
  task expect_reg(input [2:0] a, input [7:0] exp, input [8*80-1:0] what);
    begin rd(a); check(what, r, exp); end
  endtask

  // ---- line format, shared by the testbench's receiver and transmitter ----
  integer div = 1, wl = 8, pen = 0, eps = 0, stick = 0, stb = 1;
  task set_format(input integer w, input integer p, input integer e, input integer s, input integer b);
    begin
      wl = w; pen = p; eps = e; stick = s; stb = b;
      wr(LCR, ((w - 5) & 3) | (b == 2 ? 4 : 0) | (p ? 8 : 0) | (e ? 16 : 0) | (s ? 32 : 0));
    end
  endtask
  task set_divisor(input integer d);
    begin
      rd(LCR);
      wr(LCR, r | 8'h80);
      wr(RBR, d & 255);
      wr(IER, (d >> 8) & 255);
      wr(LCR, r & 8'h7f);
      div = d;
    end
  endtask
  function parity_bit(input [7:0] c);
    integer i; reg p;
    begin
      p = 1'b0;
      for (i = 0; i < wl; i = i + 1) p = p ^ c[i];
      parity_bit = stick ? ~eps[0] : (eps ? p : ~p);
    end
  endfunction

  // ---- receiver on tx: every character it decodes, and whether its frame was wrong ----
  reg  [7:0] got_c   [0:255];
  reg        got_bad [0:255];
  integer    ngot = 0;
  initial begin : receiver
    integer i; reg [7:0] c; reg bad;
    forever begin
      @(negedge tx);
      repeat (8 * div) @(posedge clk);                 // middle of the start bit
      bad = (tx !== 1'b0);
      c = 8'd0;
      for (i = 0; i < wl; i = i + 1) begin
        repeat (16 * div) @(posedge clk);
        c[i] = tx;
      end
      if (pen) begin
        repeat (16 * div) @(posedge clk);
        if (tx !== parity_bit(c)) bad = 1'b1;
      end
      for (i = 0; i < stb; i = i + 1) begin
        repeat (16 * div) @(posedge clk);
        if (tx !== 1'b1) bad = 1'b1;
      end
      got_c[ngot] = c;
      got_bad[ngot] = bad;
      ngot = ngot + 1;
    end
  end

  // ---- transmitter on rx ----
  task send(input [7:0] c, input bad_par, input bad_stop);
    integer i;
    begin
      rx = 1'b0;
      repeat (16 * div) @(posedge clk);
      for (i = 0; i < wl; i = i + 1) begin
        rx = c[i];
        repeat (16 * div) @(posedge clk);
      end
      if (pen) begin
        rx = parity_bit(c) ^ bad_par;
        repeat (16 * div) @(posedge clk);
      end
      rx = ~bad_stop;
      repeat (16 * div * stb) @(posedge clk);
      rx = 1'b1;
      repeat (16 * div) @(posedge clk);                // one bit of idle line between characters
    end
  endtask
  task send_break;
    begin
      rx = 1'b0;
      repeat (16 * div * 30) @(posedge clk);           // three frames long
      rx = 1'b1;
      repeat (16 * div * 2) @(posedge clk);
    end
  endtask

  task wait_idle;                                      // until the transmitter has finished
    integer n;
    begin
      n = 0;
      rd(LSR);
      while (!r[6] && n < 100000) begin
        repeat (8) @(posedge clk);
        rd(LSR);
        n = n + 1;
      end
      check("transmitter finishes", r[6], 1'b1);
      repeat (16 * div) @(posedge clk);                // the receiver has sampled the last stop bit
    end
  endtask

  // send the characters of s (up to 16) through THR, then compare what came out on tx
  task tx_string(input [8*16-1:0] s, input integer len);
    integer i, first;
    begin
      first = ngot;
      for (i = len - 1; i >= 0; i = i - 1) wr(RBR, s[8*i +: 8]);
      wait_idle;
      check("characters sent", ngot - first, len);
      for (i = 0; i < len && first + i < ngot; i = i + 1) begin
        check("character sent", got_c[first + i], s[8*(len-1-i) +: 8] & ((1 << wl) - 1));
        check("frame sent (start, parity, stop bits)", got_bad[first + i], 1'b0);
      end
    end
  endtask

  integer i, t0, t1, n0;

  initial begin
    repeat (3) @(posedge clk);
    reset = 1'b0;

    // ---- 1. reset values ----
    expect_reg(IER, 8'h00, "IER after reset");
    expect_reg(IIR, 8'h01, "IIR after reset: nothing pending, FIFOs off");
    expect_reg(LCR, 8'h00, "LCR after reset");
    expect_reg(MCR, 8'h00, "MCR after reset");
    expect_reg(LSR, 8'h60, "LSR after reset: transmitter empty and idle");
    expect_reg(MSR, 8'hb0, "MSR: CTS, DSR and DCD on");
    expect_reg(SCR, 8'h00, "SCR after reset");
    check("tx idle", tx, 1'b1);
    check("no interrupt after reset", irq, 1'b0);
    wr(LCR, 8'h80);
    expect_reg(RBR, 8'h01, "DLL starts at 1");
    expect_reg(IER, 8'h00, "DLM starts at 0");
    wr(LCR, 8'h00);

    // ---- 2. plain registers ----
    wr(SCR, 8'h5a);  expect_reg(SCR, 8'h5a, "SCR keeps its value");
    wr(IER, 8'hff);  expect_reg(IER, 8'h0f, "IER has 4 bits");
    wr(IER, 8'h00);
    wr(MCR, 8'hef);  expect_reg(MCR, 8'h0f, "MCR has 5 bits");
    wr(MCR, 8'h00);
    wr(LCR, 8'h9b);  expect_reg(LCR, 8'h9b, "LCR keeps its value");
    wr(RBR, 8'h34);  wr(IER, 8'h12);                  // DLAB = 1: the divisor latch
    expect_reg(RBR, 8'h34, "DLL keeps its value");
    expect_reg(IER, 8'h12, "DLM keeps its value");
    wr(LCR, 8'h03);
    expect_reg(IER, 8'h00, "DLAB = 0: IER again, unchanged");
    set_divisor(1);
    wr(FCR, 8'h07);                                   // FIFOs on, both empty
    expect_reg(IIR, 8'hc1, "IIR with the FIFOs on");

    // ---- 3. transmit, five line formats ----
    set_format(8, 0, 0, 0, 1);  tx_string("Hello, 16550!", 13);
    set_format(7, 1, 1, 0, 1);  tx_string("7E1 text", 8);
    set_format(5, 1, 0, 0, 2);  tx_string("5O2", 3);
    set_format(6, 1, 1, 1, 1);  tx_string("stick0", 6);
    set_format(6, 1, 0, 1, 2);  tx_string("stick1", 6);
    set_format(8, 0, 0, 0, 2);  tx_string("8N2", 3);
    set_format(8, 0, 0, 0, 1);

    // ---- 4. the divisor sets the bit time ----
    set_divisor(3);
    n0 = ngot;
    wr(RBR, 8'h55);
    @(negedge tx); t0 = $time;
    wait_idle;
    t1 = $time;
    check("divisor 3 character", got_c[n0], 8'h55);
    // 10 bits of 48 cycles each, then wait_idle's own polling (at most 2 x 8 + 2 cycles)
    // and its 48-cycle wait: from 528 to 546 cycles
    check("divisor 3: about 480 cycles per character", ((t1 - t0) / 10 >= 528) && ((t1 - t0) / 10 <= 546), 1'b1);
    set_divisor(1);

    // ---- 5. divisor 0 stops the port; 16 characters fill the transmit FIFO ----
    set_divisor(0);
    n0 = ngot;
    for (i = 0; i < 17; i = i + 1) wr(RBR, "a" + i);  // the 17th does not fit
    repeat (200) @(posedge clk);
    check("divisor 0: nothing sent", ngot, n0);
    rd(LSR);
    check("divisor 0: characters wait in the FIFO", r[6:5], 2'b00);
    div = 1;                                          // the receiver's timing first
    rd(LCR); wr(LCR, r | 8'h80); wr(RBR, 8'd1); wr(LCR, r);
    wait_idle;
    check("transmit FIFO holds 16", ngot - n0, 16);
    for (i = 0; i < 16; i = i + 1) check("transmit FIFO order", got_c[n0 + i], "a" + i);

    // ---- 6. receive: FIFO order, data ready, overrun ----
    wr(FCR, 8'h07);
    send("x", 0, 0);
    expect_reg(LSR, 8'h61, "LSR: data ready");
    wr(LCR, 8'h83);
    expect_reg(RBR, 8'h01, "DLAB = 1: RBR's address reads DLL");
    wr(LCR, 8'h03);
    expect_reg(LSR, 8'h61, "reading DLL takes no character");
    expect_reg(RBR, "x", "received character");
    expect_reg(LSR, 8'h60, "LSR: nothing left");
    for (i = 0; i < 17; i = i + 1) send("A" + i, 0, 0);  // one more than fits
    expect_reg(LSR, 8'h63, "LSR: data ready and overrun");
    expect_reg(LSR, 8'h61, "reading LSR clears the overrun");
    for (i = 0; i < 16; i = i + 1) expect_reg(RBR, "A" + i, "receive FIFO order");
    expect_reg(LSR, 8'h60, "receive FIFO empty");
    expect_reg(RBR, 8'h00, "RBR reads 0 when empty");

    // ---- 7. receive errors and break ----
    set_format(7, 1, 1, 0, 1);
    send(8'h2a, 0, 0);
    expect_reg(LSR, 8'h61, "7E1 character, right parity");
    expect_reg(RBR, 8'h2a, "7E1 character");
    send(8'h2b, 1, 0);
    expect_reg(LSR, 8'he5, "wrong parity: parity error and FIFO error");
    expect_reg(LSR, 8'h61, "reading LSR clears it");
    expect_reg(RBR, 8'h2b, "the character still arrives");
    set_format(8, 0, 0, 0, 1);
    send(8'h3c, 0, 1);
    expect_reg(LSR, 8'he9, "stop bit 0: framing error");
    expect_reg(RBR, 8'h3c, "the character still arrives");
    send_break;
    expect_reg(LSR, 8'hf1, "break: break bit, one character");
    expect_reg(RBR, 8'h00, "a break gives a 0 character");
    expect_reg(LSR, 8'h60, "only one character for a long break");
    send("k", 0, 0);
    expect_reg(RBR, "k", "receiving works again after the break");

    // ---- 8. interrupts ----
    wr(FCR, 8'h07);
    wr(IER, 8'h02);                                    // transmit empty, while it is empty
    check("transmit-empty interrupt at once", irq, 1'b1);
    expect_reg(IIR, 8'hc2, "IIR: transmit empty");
    check("reading IIR clears it", irq, 1'b0);
    expect_reg(IIR, 8'hc1, "IIR: nothing pending");
    n0 = ngot;
    wr(RBR, "Q");
    repeat (3) @(posedge clk);
    check("FIFO empty again (the character is in the shifter): interrupt", irq, 1'b1);
    wr(RBR, "R");
    check("writing THR clears it", irq, 1'b0);
    wait_idle;
    check("interrupt when the FIFO has emptied", irq, 1'b1);
    wr(IER, 8'h00);
    check("disabled: no interrupt", irq, 1'b0);
    wr(IER, 8'h02);
    check("enabled again while empty: interrupt", irq, 1'b1);
    wr(IER, 8'h00);

    wr(FCR, 8'h47);                                    // trigger level 4
    wr(IER, 8'h01);
    send("1", 0, 0); send("2", 0, 0); send("3", 0, 0);
    check("3 characters, trigger level 4: no interrupt yet", irq, 1'b0);
    repeat (700) @(posedge clk);
    check("4 character times later: timeout interrupt", irq, 1'b1);
    expect_reg(IIR, 8'hcc, "IIR: character timeout");
    expect_reg(RBR, "1", "first character");
    check("reading restarts the timeout", irq, 1'b0);
    send("4", 0, 0); send("5", 0, 0);
    check("4 characters: received-data interrupt", irq, 1'b1);
    expect_reg(IIR, 8'hc4, "IIR: received data");
    for (i = 0; i < 4; i = i + 1) expect_reg(RBR, "2" + i, "characters in order");
    check("FIFO empty: no interrupt", irq, 1'b0);

    wr(FCR, 8'h07);                                    // trigger level 1
    wr(IER, 8'h07);                                    // line status, received data, transmit empty
    expect_reg(IIR, 8'hc2, "only the transmitter is empty");
    for (i = 0; i < 17; i = i + 1) send("a" + i, 0, 0);
    expect_reg(IIR, 8'hc6, "overrun: line status goes first");
    rd(LSR);
    expect_reg(IIR, 8'hc4, "then received data");
    for (i = 0; i < 16; i = i + 1) rd(RBR);
    expect_reg(IIR, 8'hc1, "the transmit-empty interrupt was cleared by reading IIR before");
    wr(IER, 8'h00);

    // ---- 9. FIFOs off: one character each way ----
    wr(FCR, 8'h00);
    expect_reg(IIR, 8'h01, "IIR with the FIFOs off");
    wr(IER, 8'h01);
    send("p", 0, 0);
    expect_reg(IIR, 8'h04, "FIFOs off: interrupt with one character");
    send("q", 0, 0);
    expect_reg(LSR, 8'h63, "FIFOs off: the second character overruns");
    expect_reg(RBR, "p", "the first character stays");
    expect_reg(LSR, 8'h60, "nothing left");
    wr(IER, 8'h00);
    n0 = ngot;
    wr(RBR, "u"); wr(RBR, "v");                        // the shifter takes the first at once
    wr(RBR, "w");                                      // THR full: lost
    wait_idle;
    check("FIFOs off: two characters sent", ngot - n0, 2);
    check("FIFOs off: first character", got_c[n0], "u");
    check("FIFOs off: second character", got_c[n0 + 1], "v");
    wr(FCR, 8'h07);

    // ---- 10. loopback ----
    wr(MCR, 8'h1f);
    expect_reg(MSR, 8'hf0, "loopback: MSR follows OUT2, OUT1, DTR, RTS");
    wr(MCR, 8'h11);  expect_reg(MSR, 8'h20, "loopback: DTR -> DSR");
    wr(MCR, 8'h12);  expect_reg(MSR, 8'h10, "loopback: RTS -> CTS");
    wr(MCR, 8'h14);  expect_reg(MSR, 8'h40, "loopback: OUT1 -> RI");
    wr(MCR, 8'h18);  expect_reg(MSR, 8'h80, "loopback: OUT2 -> DCD");
    wr(MCR, 8'h10);
    expect_reg(MSR, 8'h00, "loopback: all off");
    n0 = ngot;
    wr(RBR, "L"); wr(RBR, "B");
    repeat (400) @(posedge clk);
    check("loopback: tx stays idle", ngot, n0);
    check("loopback: tx high", tx, 1'b1);
    expect_reg(RBR, "L", "loopback: received");
    expect_reg(RBR, "B", "loopback: received");
    wr(MCR, 8'h00);

    // ---- 11. FIFO reset bits; transmit break ----
    for (i = 0; i < 3; i = i + 1) send("r", 0, 0);
    wr(FCR, 8'h03);
    expect_reg(LSR, 8'h60, "FCR bit 1 empties the receive FIFO");
    set_divisor(20);
    n0 = ngot;
    for (i = 0; i < 5; i = i + 1) wr(RBR, "0" + i);
    wr(FCR, 8'h05);
    rd(LSR);
    check("FCR bit 2 empties the transmit FIFO, the shifter goes on", r[6:5], 2'b01);
    wait_idle;
    check("only the character in the shifter is sent", ngot - n0, 1);
    set_divisor(1);
    wr(LCR, 8'h43);
    repeat (2) @(posedge clk);
    check("LCR bit 6: tx held at 0", tx, 1'b0);
    wr(LCR, 8'h03);
    repeat (16 * 12) @(posedge clk);
    ngot = n0 + 1;                                     // forget what the receiver made of it

    if (errors == 0) $display("PASS    : uart16550, %0d checks", checks);
    else             $display("FAIL    : uart16550, %0d of %0d checks failed", errors, checks);
    $finish;
  end

  initial begin
    #20000000;
    $display("FAIL    : uart16550 test timed out");
    $finish;
  end
endmodule
