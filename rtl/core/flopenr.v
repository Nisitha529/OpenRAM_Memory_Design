module flopenr #(
  parameter DATA_WIDTH = 32,
  parameter [DATA_WIDTH-1:0] RESET_VALUE = {DATA_WIDTH{1'b0}}
) (
  input        clk,
  input        reset,
  input        en,
  input  [DATA_WIDTH-1:0] d,
  output reg [DATA_WIDTH-1:0] q
);

  always @(posedge clk or posedge reset) begin
    if (reset)
      q <= RESET_VALUE;
    else if (en)
      q <= d;
  end

endmodule
