module mux4 #(
  parameter DATA_WIDTH = 32
) (
  input      [DATA_WIDTH-1:0] d0,
  input      [DATA_WIDTH-1:0] d1,
  input      [DATA_WIDTH-1:0] d2,
  input      [DATA_WIDTH-1:0] d3,
  input      [1:0]  s,
  output reg [DATA_WIDTH-1:0] y
);

  always @(*) begin
    case (s)
      2'b00:   y = d0;
      2'b01:   y = d1;
      2'b10:   y = d2;
      default: y = d3;
    endcase
  end

endmodule
