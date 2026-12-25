module id_iex #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             reset,
  input             clear,
  input             enable,   // CACHE: low while a cache miss freezes the pipeline
  input             refresh,  // execute holds (not frozen) while older instructions drain:
  input      [DATA_WIDTH-1:0] rd1f,  // take its forwarded operands, which would
  input      [DATA_WIDTH-1:0] rd2f,  // otherwise disappear with them
  input      [DATA_WIDTH-1:0] rd1d,
  input      [DATA_WIDTH-1:0] rd2d,
  input      [DATA_WIDTH-1:0] pcd,
  input      [4:0]  rs1d,
  input      [4:0]  rs2d,
  input      [4:0]  rdd,
  input      [DATA_WIDTH-1:0] immextd,
  input      [DATA_WIDTH-1:0] pcplus4d,
  input      [31:0] instrd,
  output reg [DATA_WIDTH-1:0] rd1e,
  output reg [DATA_WIDTH-1:0] rd2e,
  output reg [DATA_WIDTH-1:0] pce,
  output reg [4:0]  rs1e,
  output reg [4:0]  rs2e,
  output reg [4:0]  rde,
  output reg [DATA_WIDTH-1:0] immexte,
  output reg [DATA_WIDTH-1:0] pcplus4e,
  output reg [31:0] instre    // its bits, for mtval when it is illegal
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      rd1e      <= {DATA_WIDTH{1'b0}};
      rd2e      <= {DATA_WIDTH{1'b0}};
      pce       <= {DATA_WIDTH{1'b0}};
      rs1e      <= 5'b0;
      rs2e      <= 5'b0;
      rde       <= 5'b0;
      immexte   <= {DATA_WIDTH{1'b0}};
      pcplus4e  <= {DATA_WIDTH{1'b0}};
      instre    <= 32'b0;
    end
    else if (enable) begin
      if (clear) begin
        rd1e      <= {DATA_WIDTH{1'b0}};
        rd2e      <= {DATA_WIDTH{1'b0}};
        pce       <= {DATA_WIDTH{1'b0}};
        rs1e      <= 5'b0;
        rs2e      <= 5'b0;
        rde       <= 5'b0;
        immexte   <= {DATA_WIDTH{1'b0}};
        pcplus4e  <= {DATA_WIDTH{1'b0}};
        instre    <= 32'b0;
      end
      else begin
        rd1e      <= rd1d;
        rd2e      <= rd2d;
        pce       <= pcd;
        rs1e      <= rs1d;
        rs2e      <= rs2d;
        rde       <= rdd;
        immexte   <= immextd;
        pcplus4e  <= pcplus4d;
        instre    <= instrd;
      end
    end
    else if (refresh) begin
      rd1e      <= rd1f;
      rd2e      <= rd2f;
    end
  end

endmodule
