module if_id #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             reset,
  input             clear,
  input             enable,
  input      [31:0] instrf,
  input      [DATA_WIDTH-1:0] pcf,
  input      [DATA_WIDTH-1:0] pcplus4f,
  output reg        validd,   // a fetched instruction, not a bubble (the all-zero
                              // word is an illegal instruction, so it cannot mark one)
  output reg [31:0] instrd,
  output reg [DATA_WIDTH-1:0] pcd,
  output reg [DATA_WIDTH-1:0] pcplus4d
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      instrd     <= 0;
      pcd        <= 0;
      pcplus4d   <= 0;
      validd     <= 0;
    end else if (enable) begin
      if (clear) begin
        instrd     <= 0;
        pcd        <= 0;
        pcplus4d   <= 0;
        validd     <= 0;
      end else begin
        instrd     <= instrf;
        pcd        <= pcf;
        pcplus4d   <= pcplus4f;
        validd     <= 1'b1;
      end
    end
  end

endmodule
