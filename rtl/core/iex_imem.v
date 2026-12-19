module iex_imem #(
  parameter DATA_WIDTH = 32
) (
  input             clk,
  input             reset,
  input             enable,   // CACHE: low while a cache miss freezes the pipeline
  input      [DATA_WIDTH-1:0] aluresulte,
  input      [DATA_WIDTH-1:0] writedatae, // store data, already in its byte lanes (store_align)
  input      [DATA_WIDTH/8-1:0] wmaske,     // store byte mask
  input      [4:0]  rde,
  input      [DATA_WIDTH-1:0] pcplus4e,
  input      [DATA_WIDTH-1:0] xdatae,     // mtval if it traps, else the value a CSR instruction writes
  input      [11:0] csraddre,
  output reg [DATA_WIDTH-1:0] aluresulm,
  output reg [DATA_WIDTH-1:0] writedatm,
  output reg [DATA_WIDTH/8-1:0] wmaskm,
  output reg [4:0]  rdm,
  output reg [DATA_WIDTH-1:0] pcplus4m,
  output reg [DATA_WIDTH-1:0] xdatam,
  output reg [11:0] csraddrm
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      aluresulm   <= 0;
      writedatm   <= 0;
      wmaskm      <= 0;
      rdm         <= 0;
      pcplus4m    <= 0;
      xdatam      <= 0;
      csraddrm    <= 0;
    end else if (enable) begin
      aluresulm   <= aluresulte;
      writedatm   <= writedatae;
      wmaskm      <= wmaske;
      rdm         <= rde;
      pcplus4m    <= pcplus4e;
      xdatam      <= xdatae;
      csraddrm    <= csraddre;
    end
  end

endmodule
