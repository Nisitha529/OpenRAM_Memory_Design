module mux2 #(
  parameter DATA_WIDTH = 32
) (
  input      [DATA_WIDTH-1:0] d0,
  input      [DATA_WIDTH-1:0] d1,
  input             s,
  output reg [DATA_WIDTH-1:0] y
);

  always @(*) begin
    y = s ? d1 : d0;
  end

endmodule
