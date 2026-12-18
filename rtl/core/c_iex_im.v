module c_iex_im(
  input             clk,
  input             reset,
  input             clear,    // bubble (a divide holds execute, or a redirect); only when enabled
  input             enable,   // CACHE: low while a cache miss freezes the pipeline
  input             regwritee,
  input             memwritee,
  input       [1:0] resultsrce,
  input       [2:0] funct3e,  // load/store size, carried to writeback
  input             valide,   // a real instruction, not a bubble (instret)
  input             exce,     // it traps (its other controls are already zero)
  input       [3:0] causee,
  input             mrete,
  input             csrwe,    // it writes a CSR at commit
  output reg        regwritem,
  output reg        memwritem,
  output reg  [1:0] resultsrcm,
  output reg  [2:0] funct3m,
  output reg        validm,
  output reg        excm,
  output reg  [3:0] causem,
  output reg        mretm,
  output reg        csrwm
);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      regwritem   <= 0;
      memwritem   <= 0;
      resultsrcm  <= 0;
      funct3m     <= 0;
      validm      <= 0;
      excm        <= 0;
      causem      <= 0;
      mretm       <= 0;
      csrwm       <= 0;
    end
    else if (enable && clear) begin
      regwritem   <= 0;
      memwritem   <= 0;
      resultsrcm  <= 0;
      funct3m     <= 0;
      validm      <= 0;
      excm        <= 0;
      causem      <= 0;
      mretm       <= 0;
      csrwm       <= 0;
    end
    else if (enable) begin
      regwritem   <= regwritee;
      memwritem   <= memwritee;
      resultsrcm  <= resultsrce;
      funct3m     <= funct3e;
      validm      <= valide;
      excm        <= exce;
      causem      <= causee;
      mretm       <= mrete;
      csrwm       <= csrwe;
    end
  end

endmodule
