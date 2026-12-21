// Atomic instructions (A extension): lr.w, sc.w and the nine amo*.w.
//
// The module sits between the core's memory stage and the memory. The core treats an
// atomic like a load whose answer takes longer: while busy is high the whole pipeline is
// held (riscv_module.v), as if a cache had frozen it.
//
//   amo*.w  1. READ   the old value is read, like an ordinary load
//           2. CALC   the new value is computed from registers, and its store is
//                     requested. The path cache -> ALU -> cache is split here
//           3. WRITE  an ordinary store. rd gets the old value
//   lr.w    a load that also remembers its address (the reservation)
//   sc.w    with a reservation for its address: one cycle that requests the store, then
//           WRITE; rd = 0. Without: no store; rd = 1
//
// Atomicity: the memory stage is the commit point, so a trap or an interrupt comes before
// or after an atomic and never inside it, and this core has no other hart. The DMA of
// the accelerator is not locked out: software must not use atomics on its buffers.
//
// The reservation covers one word. Every sc.w that completes clears it, whether it stored
// or not: Linux relies on that when it returns from a trap. A trap clears it as well, so
// an sc.w can never use a reservation made before the operating system switched tasks.
// Ordinary stores leave it alone. The specification allows other choices for the last
// two; these are the same as Spike's. aq and rl need nothing here, because the core
// finishes its memory accesses one by one, in order.
//
// While freeze is high the current step repeats its request; the values it uses come from
// registers, so repeating a store changes nothing.
//
// 32-bit only: the .d forms would be needed at DATA_WIDTH = 64.
module atomic #(
  parameter DATA_WIDTH = 32
) (
  input                       clk,
  input                       reset,
  input                       freeze,        // CACHE: the memory has not answered yet
  input                       trap,          // a trap is taken now
  // memory stage of the core
  input                       amom,          // an amo*.w
  input                       lrm,
  input                       scm,
  input      [4:0]            funct5m,       // which amo: instruction bits 31:27
  input                       readm,         // a load, lr.w or amo*.w
  input                       writem,        // an ordinary store
  input      [DATA_WIDTH-1:0] addrm,
  input      [DATA_WIDTH-1:0] storem,        // store data; rs2 of an atomic
  output     [DATA_WIDTH-1:0] resultm,       // read data for the core; result of an atomic
  output                      busy,          // the atomic needs another step: hold the core
  // memory
  input      [DATA_WIDTH-1:0] readdatam,
  output                      memreadm,      // this step reads
  output                      memwritem,     // this step writes
  output     [DATA_WIDTH-1:0] writedatam,
  output                      store_next     // request the store for the next cycle
);

  localparam S_READ = 2'd0, S_CALC = 2'd1, S_WRITE = 2'd2;
  reg [1:0]            state;
  reg [DATA_WIDTH-1:0] old;                  // the value amo*.w read
  reg                  resv_valid;
  reg [DATA_WIDTH-1:2] resv_addr;

  wire writing = (state == S_WRITE);
  wire sc_ok   = scm & resv_valid & (resv_addr == addrm[DATA_WIDTH-1:2]);

  // Depends on registers only, not on freeze
  assign busy       = (amom | sc_ok) & ~writing;
  assign store_next = (amom & (state == S_CALC)) | (sc_ok & ~writing);

  always @(posedge clk or posedge reset) begin
    if (reset) begin
      state      <= S_READ;
      old        <= {DATA_WIDTH{1'b0}};
      resv_valid <= 1'b0;
      resv_addr  <= {(DATA_WIDTH-2){1'b0}};
    end else if (!freeze) begin
      case (state)
        S_READ:
          if (amom) begin
            old   <= readdatam;
            state <= S_CALC;
          end else if (sc_ok)
            state <= S_WRITE;
        S_CALC:  state <= S_WRITE;
        default: state <= S_READ;            // the atomic leaves the memory stage
      endcase

      if (lrm) begin
        resv_valid <= 1'b1;
        resv_addr  <= addrm[DATA_WIDTH-1:2];
      end else if (trap || (scm && !busy))
        resv_valid <= 1'b0;
    end
  end

  // The new value of amo*.w, from registers
  reg  [DATA_WIDTH-1:0] result;
  wire                  less_s = ($signed(old) < $signed(storem));
  wire                  less_u = (old < storem);
  always @(*) begin
    case (funct5m)
      5'b00001: result = storem;                         // amoswap
      5'b00000: result = old + storem;                   // amoadd
      5'b00100: result = old ^ storem;                   // amoxor
      5'b01100: result = old & storem;                   // amoand
      5'b01000: result = old | storem;                   // amoor
      5'b10000: result = less_s ? old : storem;          // amomin
      5'b10100: result = less_s ? storem : old;          // amomax
      5'b11000: result = less_u ? old : storem;          // amominu
      default:  result = less_u ? storem : old;          // amomaxu (11100)
    endcase
  end

  assign memreadm   = readm & ~(amom & (state != S_READ));
  assign memwritem  = writem | writing;
  assign writedatam = amom ? result : storem;
  assign resultm    = amom ? old :
                      scm  ? {{(DATA_WIDTH-1){1'b0}}, ~writing} : readdatam;

  // a misaligned address traps before it gets here
  wire unused_bits = &{1'b0, addrm[1:0]};

endmodule
