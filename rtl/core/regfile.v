module regfile #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             we3,
  input      [4:0]  a1,
  input      [4:0]  a2,
  input      [4:0]  a3,
  input      [DATA_WIDTH-1:0] wd3,
  output     [DATA_WIDTH-1:0] rd1,
  output     [DATA_WIDTH-1:0] rd2
);

  reg [DATA_WIDTH-1:0] rf [31:0];  // 32 registers, whatever their width

  assign rd1 = (a1 != 0) ? rf[a1] : {DATA_WIDTH{1'b0}};
  assign rd2 = (a2 != 0) ? rf[a2] : {DATA_WIDTH{1'b0}};

  always @(negedge clk) begin
    if (we3)
      rf[a3] <= wd3;
  end

endmodule
