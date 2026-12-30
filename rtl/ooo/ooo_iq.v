// ooo_iq.v - an issue queue: instructions wait here until their operands are ready.
//
// This is where the order of the program is left: in every cycle the oldest instruction whose
// operands are ready goes to its unit, whatever the ones in front of it still wait for.
//
// The entries are kept in program order, entry 0 the oldest; when one leaves, the ones behind it
// move up. ready has a bit for every physical register: its value can be read in this cycle
// (ooo_prf.v). An operand that an instruction does not use is register 0, which is always ready.
//
// rid is the instruction's place in the reorder buffer, with one bit more, so that two of them
// can be compared: a is younger than b if a - b is positive as a signed number.
module ooo_iq #(
  parameter N  = 8,              // entries
  parameter PW = 8               // bits of data that travel with an instruction
) (
  input               clk,
  input               reset,
  input               flush,     // drop everything
  input               kill,      // drop what is younger than kill_rid
  input      [5:0]    kill_rid,
  output              full,
  input               put,       // never when full, nor together with kill or flush
  input      [5:0]    put_rid,
  input      [5:0]    put_s1,
  input      [5:0]    put_s2,
  input      [PW-1:0] put_data,
  input      [63:0]   ready,
  input               take,      // the unit can take an instruction
  output              go,        // it gets this one
  output reg [5:0]    go_rid,
  output reg [5:0]    go_s1,
  output reg [5:0]    go_s2,
  output reg [PW-1:0] go_data
);
  integer i, j, k;

  reg [N-1:0]  v;
  reg [5:0]    rid  [0:N-1];
  reg [5:0]    s1   [0:N-1];
  reg [5:0]    s2   [0:N-1];
  reg [PW-1:0] data [0:N-1];

  function younger(input [5:0] a, input [5:0] b);
    reg [5:0] d;
    begin
      d = a - b;
      younger = !d[5] && (d != 6'd0);
    end
  endfunction

  assign full = v[N-1];

  // the oldest one that is ready
  reg         any;
  reg [N-1:0] at_or_above;         // the entries from the chosen one on
  always @(*) begin
    any = 1'b0;
    go_rid = rid[0]; go_s1 = s1[0]; go_s2 = s2[0]; go_data = data[0];
    at_or_above = {N{1'b0}};
    for (i = N - 1; i >= 0; i = i - 1)
      if (v[i] && ready[s1[i]] && ready[s2[i]]) begin
        any = 1'b1;
        go_rid = rid[i]; go_s1 = s1[i]; go_s2 = s2[i]; go_data = data[i];
        at_or_above = {N{1'b1}} << i;
      end
  end
  assign go = any && take;

  // which entries stay
  reg [N-1:0] keep;
  always @(*)
    for (j = 0; j < N; j = j + 1)
      keep[j] = v[j] && !(kill && younger(rid[j], kill_rid));

  wire [N-1:0] move = go ? at_or_above : {N{1'b0}};       // these take the entry above them
  // the new instruction goes behind the last one
  wire [N-1:0] v_moved = go ? (v >> 1) : v;               // (valid entries have no gaps)
  wire [N-1:0] slot    = ~v_moved & {v_moved[N-2:0], 1'b1};

  always @(posedge clk or posedge reset)
    if (reset)
      v <= {N{1'b0}};
    else if (flush)
      v <= {N{1'b0}};
    else
      for (k = 0; k < N; k = k + 1)
        if (put && slot[k]) v[k] <= 1'b1;
        else if (move[k])   v[k] <= (k + 1 < N) ? keep[(k + 1 < N) ? k + 1 : k] : 1'b0;
        else                v[k] <= keep[k];

  always @(posedge clk)
    for (k = 0; k < N; k = k + 1)
      if (put && slot[k]) begin
        rid[k] <= put_rid; s1[k] <= put_s1; s2[k] <= put_s2; data[k] <= put_data;
      end else if (move[k] && k + 1 < N) begin
        rid[k] <= rid[(k + 1 < N) ? k + 1 : k]; s1[k] <= s1[(k + 1 < N) ? k + 1 : k];
        s2[k]  <= s2[(k + 1 < N) ? k + 1 : k];  data[k] <= data[(k + 1 < N) ? k + 1 : k];
      end

endmodule
