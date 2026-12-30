// ooo_rename.v - register renaming.
//
// The program knows 32 registers; the core has 64 physical ones. Every instruction that writes a
// register gets a new physical register for its result, so two instructions that only reuse a
// register name no longer have to wait for each other.
//
//   map       the physical register that holds each program register now, as the instructions
//             entering the core see it (it runs ahead, along the guessed path)
//   cmap      the same as of the last finished (committed) instruction
//   free list the 32 physical registers that hold no program register, in a ring of 32 places:
//             the places from chead to head belong to instructions still in the core, the rest
//             are free. An instruction takes the register at head. When it commits, the register
//             that held rd before it is no longer needed by anyone, and goes into the place its
//             own came from. The reorder buffer has 32 entries, so a free one is always there
//
// Going back after a wrong guess: every branch and every jalr keeps a copy of map and head (a
// checkpoint, 8 of them), taken just behind itself. kill puts them back in one cycle. flush (a
// trap, or an instruction that changes the state of the core) goes back to cmap and chead.
//
// Physical register 0 is x0: always 0, never handed out.
module ooo_rename (
  input             clk,
  input             reset,
  // the instruction in decode; go: it enters the core at this edge
  input      [4:0]  rs1,
  input      [4:0]  rs2,
  input      [4:0]  rd,
  input             wr,
  input             ck,           // it needs a checkpoint
  input             go,
  output     [5:0]  p1,
  output     [5:0]  p2,
  output     [5:0]  pd,           // its new register (0 if it writes none)
  output     [5:0]  pold,         // the one that held rd before
  output     [3:0]  ck_id,        // the checkpoint it gets
  output            ck_full,
  // commit
  input             cm_wr,        // an instruction commits that wrote cm_rd
  input      [4:0]  cm_rd,
  input      [5:0]  cm_pd,
  input      [5:0]  cm_pold,
  input             cm_ck,        // ... one that holds a checkpoint (the oldest)
  // going back
  input             kill,
  input      [3:0]  kill_ck,
  input             flush,
  output     [191:0] cmap_o       // for testbenches: the committed state
);
  integer i;

  reg [191:0] map, cmap;                 // 32 x 6 bits
  reg [5:0]   freel [0:31];
  reg [5:0]   head, chead;               // one bit more than the ring needs, to tell full from empty
  reg [191:0] ck_map  [0:7];
  reg [5:0]   ck_head [0:7];
  reg [3:0]   ck_t, ck_h;                // the next checkpoint, the oldest one

  assign p1    = map[rs1*6 +: 6];
  assign p2    = map[rs2*6 +: 6];
  assign pold  = map[rd*6 +: 6];
  assign pd    = wr ? freel[head[4:0]] : 6'd0;
  assign ck_id = ck_t;
  assign ck_full = (ck_t - ck_h == 4'd8);
  assign cmap_o  = cmap;

  // the map behind the instruction in decode
  reg [191:0] map_n;
  always @(*) begin
    map_n = map;
    if (wr) map_n[rd*6 +: 6] = pd;
  end
  wire [5:0] head_n = head + {5'd0, wr};

  always @(posedge clk or posedge reset)
    if (reset) begin
      for (i = 0; i < 32; i = i + 1) begin
        map[i*6 +: 6]  <= i[5:0];
        cmap[i*6 +: 6] <= i[5:0];
        freel[i]       <= i[5:0] + 6'd32;
      end
      head  <= 6'd0;
      chead <= 6'd0;
      ck_t  <= 4'd0;
      ck_h  <= 4'd0;
    end else begin
      if (cm_wr) begin
        cmap[cm_rd*6 +: 6]  <= cm_pd;
        freel[chead[4:0]]   <= cm_pold;
        chead               <= chead + 6'd1;
      end
      if (cm_ck) ck_h <= ck_h + 4'd1;

      // Nothing commits in a flush cycle, so cmap and chead are up to date then
      if (flush) begin
        map  <= cmap;
        head <= chead;
        ck_t <= 4'd0;
        ck_h <= 4'd0;
      end else if (kill) begin
        map  <= ck_map[kill_ck[2:0]];
        head <= ck_head[kill_ck[2:0]];
        ck_t <= kill_ck + 4'd1;
      end else if (go) begin
        map  <= map_n;
        head <= head_n;
        if (ck) ck_t <= ck_t + 4'd1;
      end
    end

  always @(posedge clk)
    if (go && ck) begin
      ck_map[ck_t[2:0]]  <= map_n;
      ck_head[ck_t[2:0]] <= head_n;
    end

endmodule
