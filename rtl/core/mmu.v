// mmu.v - Sv32 address translation for data and instructions (milestone 5, steps 5b and 5c).
// The plan is in docs/milestone5_supervisor_vm.md, sections 3, 7, 8 and 9.
//
// Two TLBs (tlb.v): one for loads, stores and atomics, one for instruction fetches. An
// entry is only written from a leaf with V = 1, A = 1 and no reserved combination; its
// permissions are checked on every hit. flush (sfence.vma or a satp write committing)
// empties both. Address-space IDs do not exist (they read 0 in satp).
//
// Data (execute stage, same cycle as the address): pa is the physical address, or va itself
// when nothing is translated (priv, the mode after MPRV, is machine, or satp is off). The
// access then goes on, faults (pfault: page fault, cause 13 or 15; afault: access fault,
// cause 5 or 7) or misses: execute waits. Permissions: user mode needs U; supervisor mode on
// a U page needs SUM; a load needs R, or X with MXR; a store or atomic needs W; A = 1, and
// D = 1 for a store (nothing writes A or D: software sets them after the page fault).
//
// Instructions (fetch stage, same cycle as the fetch address iva, in the mode ipriv; MPRV
// does not apply): iok says the fetch may go out at ipa; ipfault / iafault that it faults
// (cause 12 / 1, carried with the instruction to decode); none of them, that it misses: the
// core then keeps fetching the same address and sends bubbles to decode. A fetch needs X,
// A = 1, and U = 1 exactly in user mode.
//
// Walker: one for both. On a data miss, once the data port is free (no cache stall, no
// atomic in its second step), it reads the level-1 entry at satp.PPN x 4096 + VPN[1] x 4,
// then, for a pointer, the level-0 entry. A fetch miss is walked when no data access waits
// and execute holds no load, store or atomic; a data access that arrives during that walk
// waits for it (miss). The reads go out on the core's data port like loads (wsel picks the
// walker's address, wreq says the read goes out): one cycle later rdata holds the entry,
// unless the cache stalls (freeze), in which case the request stays. An entry address
// without RAM is an access fault, read nowhere. A bad entry (V = 0, W without R, a pointer
// with D, A or U set, a pointer at level 0, a megapage whose low page bits are not 0,
// A = 0) is a page fault. A fault is kept for the access that waits for it (kf for data,
// ikf for the fetch of that page), which then traps; no TLB is written. A good leaf goes to
// the TLB, and the next cycle's lookup hits. A leaf whose physical page lies above 4 GB is
// written too; using it is an access fault.
//
// kill (a redirect) ends a walk at once; an answer still on its way is ignored. A data walk
// also ends when execute stops asking (an interrupt was attached meanwhile), a fetch walk
// when fetching moves to another page (a taken branch).
module mmu #(
  parameter DTLB_ENTRIES = 8,
  parameter ITLB_ENTRIES = 8
) (
  input             clk,
  input             reset,
  input             freeze,     // the memory has not answered: nothing moves
  input             hold,       // freeze, or an atomic's second step: execute does not move
  input             kill,       // a redirect drops everything younger than the memory stage
  input             flush,      // empty both TLBs
  input             satp_mode,  // 1: Sv32
  input      [21:0] satp_ppn,
  // the data access in execute
  input             req,        // a load, store or atomic, aligned, trapping for no other reason
  input             store,      // ... that writes (store, sc.w, amo*.w)
  input      [31:0] va,
  input      [1:0]  priv,       // its mode: 11 machine, 01 supervisor, 00 user (MPRV applied)
  input             sum,
  input             mxr,
  output     [31:0] pa,
  output            miss,       // execute waits
  output            pfault,
  output            afault,
  // the fetch address sent now
  input      [31:0] iva,
  input      [1:0]  ipriv,
  output     [31:0] ipa,
  output            iok,
  output            ipfault,
  output            iafault,
  // the walker's reads, on the core's data port
  output            wsel,       // the data port carries the walker's address
  output            wreq,       // ... and its read goes out
  output     [31:0] waddr,
  input             waddr_mem,  // the SoC: RAM is at waddr
  input      [31:0] rdata
);

  localparam W_IDLE = 2'd0, W_L1 = 2'd1, W_L0 = 2'd2;

  reg [1:0]  state;
  reg        wfor_i;                               // the walk is for a fetch
  reg [19:0] wvpn;                                 // the page being walked
  reg [31:0] wa;                                   // the entry address being read
  reg        kf, kf_page;                          // a fault kept for the data access
  reg        ikf, ikf_page;                        // ... for fetches from page ikf_vpn
  reg [19:0] ikf_vpn;

  // the entry that has just arrived (state W_L1 / W_L0, not frozen)
  wire        e_v    = rdata[0], e_r = rdata[1], e_w = rdata[2], e_x = rdata[3], e_a = rdata[6];
  wire [21:0] e_ppn  = rdata[31:10];
  wire        e_leaf = e_r | e_x;
  // invalid: V = 0, W without R, or a pointer with D, A or U set (reserved there, as on Spike)
  wire        e_bad  = ~e_v | (~e_r & e_w) | (~e_leaf & (rdata[7] | rdata[6] | rdata[4]));

  // the access the walk is for still wants it
  wire        still   = wfor_i ? (iva[31:12] == wvpn) : req;
  wire        arrived = (state != W_IDLE) & ~freeze;
  wire        e_fault = e_bad | (state == W_L0 && !e_leaf) |
                        (e_leaf & (~e_a | (state == W_L1 && e_ppn[9:0] != 10'd0)));
  wire        fill    = arrived & ~kill & still & e_leaf & ~e_fault;

  // ---------------- data ----------------
  wire        d_hit, d_mega;
  wire [21:0] d_ppn;
  wire [7:1]  d_fl;
  tlb #(.ENTRIES(DTLB_ENTRIES)) u_dtlb (
    .clk(clk), .reset(reset), .flush(flush),
    .vpn(va[31:12]), .hit(d_hit), .ppn(d_ppn), .mega(d_mega), .flags(d_fl),
    .fill(fill & ~wfor_i), .fill_vpn(wvpn), .fill_ppn(e_ppn), .fill_mega(state == W_L1),
    .fill_flags(rdata[7:1])
  );

  wire translate = satp_mode & (priv != 2'b11);
  assign pa = !translate ? va :
              d_mega ? {d_ppn[19:10], va[21:0]} : {d_ppn[19:0], va[11:0]};
  wire ok_mode = (priv == 2'b00) ? d_fl[4] : (~d_fl[4] | sum);
  wire ok_rw   = store ? d_fl[2] : (d_fl[1] | (d_fl[3] & mxr));
  wire ok_ad   = d_fl[6] & (~store | d_fl[7]);
  wire d_bad   = ~(ok_mode & ok_rw & ok_ad);
  wire d_high  = (d_ppn[21:20] != 2'b00);          // above the 32-bit physical space

  wire want_d  = req & translate & ~d_hit & ~kf;
  wire ibusy   = (state != W_IDLE) & wfor_i;       // the port belongs to a fetch walk
  assign miss   = req & (want_d | ibusy);
  assign pfault = req & translate & (kf ? kf_page : (d_hit & d_bad));
  assign afault = req & translate & (kf ? ~kf_page : (d_hit & ~d_bad & d_high));

  // ---------------- instructions ----------------
  wire        i_hit, i_mega;
  wire [21:0] i_ppn;
  wire [7:1]  i_fl;
  tlb #(.ENTRIES(ITLB_ENTRIES)) u_itlb (
    .clk(clk), .reset(reset), .flush(flush),
    .vpn(iva[31:12]), .hit(i_hit), .ppn(i_ppn), .mega(i_mega), .flags(i_fl),
    .fill(fill & wfor_i), .fill_vpn(wvpn), .fill_ppn(e_ppn), .fill_mega(state == W_L1),
    .fill_flags(rdata[7:1])
  );

  wire itranslate = satp_mode & (ipriv != 2'b11);
  assign ipa = !itranslate ? iva :
               i_mega ? {i_ppn[19:10], iva[21:0]} : {i_ppn[19:0], iva[11:0]};
  wire i_bad   = ~(i_fl[3] & i_fl[6] & ((ipriv == 2'b00) ? i_fl[4] : ~i_fl[4]));
  wire i_high  = (i_ppn[21:20] != 2'b00);
  wire ikf_m   = ikf & (iva[31:12] == ikf_vpn);
  wire want_i  = itranslate & ~i_hit & ~ikf_m;
  assign iok     = ~itranslate | (~ikf_m & i_hit & ~i_bad & ~i_high);
  assign ipfault = itranslate & (ikf_m ? ikf_page : (i_hit & i_bad));
  assign iafault = itranslate & (ikf_m ? ~ikf_page : (i_hit & ~i_bad & i_high));

  // ---------------- walker ----------------
  wire        start_d = (state == W_IDLE) & want_d & ~hold & ~kill & ~flush;
  wire        start_i = (state == W_IDLE) & ~want_d & want_i & ~req & ~hold & ~kill & ~flush;
  wire        start   = start_d | start_i;
  wire [19:0] svpn    = start_d ? va[31:12] : iva[31:12];

  wire [33:0] a1 = {satp_ppn, svpn[19:10], 2'b00};
  wire [33:0] a0 = {e_ppn, wvpn[9:0], 2'b00};
  wire        go_l0 = arrived & (state == W_L1) & still & ~kill & ~e_bad & ~e_leaf;

  assign wsel  = start | ((state != W_IDLE) & freeze) | go_l0;
  assign waddr = start ? a1[31:0] : go_l0 ? a0[31:0] : wa;
  wire   wfits = start ? (a1[33:32] == 2'b00) : go_l0 ? (a0[33:32] == 2'b00) : 1'b1;
  assign wreq  = wsel & wfits & waddr_mem;

  // a fault for the access the walk is for: kind 1 page fault, 0 access fault
  task keep(input for_i, input [19:0] vpn, input page);
    begin
      if (for_i) begin ikf <= 1'b1; ikf_page <= page; ikf_vpn <= vpn; end
      else       begin kf  <= 1'b1; kf_page  <= page; end
    end
  endtask

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      state <= W_IDLE;
      wfor_i <= 1'b0;
      wvpn <= 20'd0;
      wa <= 32'd0;
      kf <= 1'b0;
      kf_page <= 1'b0;
      ikf <= 1'b0;
      ikf_page <= 1'b0;
      ikf_vpn <= 20'd0;
    end else begin
      // a kept data fault lives until its instruction leaves execute; a kept fetch fault
      // until fetching leaves its page
      if (kill || (kf && !hold))
        kf <= 1'b0;
      if (kill || flush || (ikf && iva[31:12] != ikf_vpn))
        ikf <= 1'b0;

      if (kill) begin
        state <= W_IDLE;
      end else if (start) begin
        wfor_i <= start_i;
        wvpn   <= svpn;
        wa     <= a1[31:0];
        if (wfits && waddr_mem) state <= W_L1;
        else keep(start_i, svpn, 1'b0);                       // no RAM there
      end else if (arrived) begin
        state <= W_IDLE;
        if (!still) begin
          // the access that wanted it is gone: drop the walk
        end else if (e_fault) begin
          keep(wfor_i, wvpn, 1'b1);                           // page fault
        end else if (e_leaf) begin
          // fill (u_dtlb / u_itlb)
        end else if (wfits && waddr_mem) begin                 // a pointer at level 1
          wa    <= a0[31:0];
          state <= W_L0;
        end else begin
          keep(wfor_i, wvpn, 1'b0);
        end
      end
    end
  end

  wire unused_bits = &{1'b0, rdata[9:8], d_fl[5], i_fl[5], i_fl[2], i_fl[1], i_fl[7]};  // G, RSW; R W D for fetches

endmodule
