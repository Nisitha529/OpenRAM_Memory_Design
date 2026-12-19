module flopr #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             reset,
  input      [DATA_WIDTH-1:0] d,
  output reg [DATA_WIDTH-1:0] q
);

  always @(posedge clk or posedge reset) begin
    if (reset)
      q <= {DATA_WIDTH{1'b0}};
    else
      q <= d;
  end

endmodule
