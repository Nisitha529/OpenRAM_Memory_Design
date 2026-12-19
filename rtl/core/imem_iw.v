module imem_iw #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             reset,
  input             enable,   // CACHE: low while a cache miss freezes the pipeline
  input      [DATA_WIDTH-1:0] aluresultm,
  input      [DATA_WIDTH-1:0] readdatam,
  input      [4:0]  rdm,
  input      [DATA_WIDTH-1:0] pcplus4m,
  output reg [DATA_WIDTH-1:0] aluresultw,
  output reg [DATA_WIDTH-1:0] readdataw,
  output reg [4:0]  rdw,
  output reg [DATA_WIDTH-1:0] pcplus4w
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      aluresultw <= 0;
      readdataw  <= 0;
      rdw        <= 0;
      pcplus4w   <= 0;
    end else if (enable) begin
      aluresultw <= aluresultm;
      readdataw  <= readdatam;
      rdw        <= rdm;
      pcplus4w   <= pcplus4m;
    end
  end

endmodule
