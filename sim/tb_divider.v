// Unit test of rtl/core/divider.v: random divides checked against Verilog's own / and %.
//
// Every divide is checked for its result and its length (33 cycles, 1 for a division by
// zero), and its result must hold while the pipeline is frozen. Before most of them another
// divide is started and dropped at a random moment, in one of three ways:
//   0  cancel for one cycle, and the next divide follows at once
//   1  cancel for one cycle, then a few cycles without a divide
//   2  no cancel: the request just disappears for a few cycles
// The dropped divide must leave no trace in the next one.
`timescale 1ns/1ps
module tb_divider;

  reg         clk = 0, reset = 1;
  reg         req = 0, cancel = 0, advance = 0;
  reg  [31:0] a = 0, b = 0;
  reg  [1:0]  f = 0;
  wire        stall;
  wire [31:0] y;

  always #5 clk = ~clk;

  divider dut (
    .clk(clk), .reset(reset), .req(req), .cancel(cancel), .advance(advance),
    .a(a), .b(b), .funct3(f), .stall(stall), .y(y)
  );

  integer seed = 1, errors = 0, divides = 0, dropped = 0;
  integer i, how, wait_cycles, length;

  // the result the RISC-V specification asks for
  function [31:0] expected(input [31:0] a, input [31:0] b, input [1:0] f);
    reg signed [31:0] sa, sb, sq, sr;
    begin
      sa = a;
      sb = b;
      if (b == 0)
        expected = f[1] ? a : 32'hffff_ffff;
      else if (!f[0] && a == 32'h8000_0000 && b == 32'hffff_ffff)
        expected = f[1] ? 32'd0 : a;
      else if (f[0])
        expected = f[1] ? a % b : a / b;
      else begin
        sq = sa / sb;
        sr = sa % sb;
        expected = f[1] ? sr : sq;
      end
    end
  endfunction

  // random operand, often one of the awkward values
  function [31:0] operand(input integer pick);
    case (pick & 7)
      0: operand = 32'd0;
      1: operand = 32'd1;
      2: operand = 32'hffff_ffff;
      3: operand = 32'h8000_0000;
      4: operand = 32'h7fff_ffff;
      5: operand = (pick >> 3) & 32'hff;
      default: operand = {pick[15:0], pick[31:16]} ^ 32'h5a5a_1234;
    endcase
  endfunction

  task error(input [511:0] what);
    begin
      errors = errors + 1;
      if (errors <= 5)
        $display("FAIL: %0s (a=%h b=%h funct3=%b: got %h, expected %h, %0d cycles)",
                 what, a, b, f, y, expected(a, b, f), length);
    end
  endtask

  task new_operands;
    begin
      a = operand($random(seed));
      b = operand($random(seed));
      f = $random(seed);
    end
  endtask

  // All inputs change just after a falling edge; the divider samples rising edges.
  task step;
    begin
      @(negedge clk);
      #1;
    end
  endtask

  // run one divide to the end and check it
  task run_divide;
    begin
      new_operands;
      req    = 1;
      length = 0;
      #1;
      while (stall && length < 100) begin
        advance = $random(seed);              // a freeze must not matter here
        step;
        length = length + 1;
      end
      if (y !== expected(a, b, f))          error("wrong result");
      if (length != (b == 0 ? 1 : 33))      error("wrong length");
      advance = 0;                            // frozen: the result must hold
      repeat ($random(seed) & 3) begin
        step;
        if (stall || y !== expected(a, b, f)) error("result lost while frozen");
      end
      advance = 1;                            // the divide leaves execute
      step;
      req     = 0;
      divides = divides + 1;
    end
  endtask

  // start a divide and drop it after a random number of cycles
  task drop_divide;
    begin
      new_operands;
      req     = 1;
      advance = 0;
      repeat ($random(seed) & 31) step;
      repeat ($random(seed) & 3)  step;
      how         = ($random(seed) & 32'h7fff_ffff) % 3;
      wait_cycles = $random(seed) & 3;
      if (how != 2) begin
        cancel = 1;
        #1;
        if (stall) error("stall is high during cancel");
        step;
        cancel = 0;
      end
      if (how != 0) begin
        req = 0;
        repeat (wait_cycles + (how == 2)) step;
      end
      dropped = dropped + 1;
    end
  endtask

  initial begin
    repeat (3) @(negedge clk);
    #1 reset = 0;
    for (i = 0; i < 6000; i = i + 1) begin
      if ($random(seed) & 3) drop_divide;
      run_divide;
      repeat ($random(seed) & 1) step;
    end
    if (errors == 0)
      $display("PASS: %0d divides correct, %0d others dropped halfway without a trace", divides, dropped);
    else
      $display("FAIL: %0d errors in %0d divides", errors, divides);
    $finish;
  end

endmodule
