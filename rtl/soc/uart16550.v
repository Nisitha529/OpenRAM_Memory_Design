// uart16550.v - serial port compatible with the 16550A (SOC-3): the "ns16550a" that Linux's
// 8250 driver and OpenSBI's uart8250 driver use, with registers 4 bytes apart (device tree:
// reg-shift = 2, reg-io-width = 4).
//
// Registers (byte offset = 4 x index); only bits 7:0 are used:
//   0  RBR  read:  the oldest received character, taken out of the receive FIFO
//      THR  write: a character to send, put into the transmit FIFO
//      DLL  divisor latch, low byte, while LCR.DLAB = 1
//   1  IER  interrupt enable: 0 received data, 1 transmit FIFO empty, 2 line status,
//           3 modem status.  DLM, the divisor latch's high byte, while LCR.DLAB = 1
//   2  IIR  read:  the most important pending interrupt; bit 0 = 0 when there is one,
//           bits 7:6 = 11 while the FIFOs are on
//      FCR  write: 0 FIFOs on, 1 empty the receive FIFO, 2 empty the transmit FIFO,
//           7:6 receive trigger level: 1, 4, 8 or 14 characters
//   3  LCR  line control: 1:0 data bits - 5, 2 two stop bits, 3 parity on, 4 even parity,
//           5 stick parity, 6 break (the line is held at 0), 7 DLAB
//   4  MCR  modem control: 0 DTR, 1 RTS, 2 OUT1, 3 OUT2, 4 loopback
//   5  LSR  line status: 0 data ready, 1 overrun, 2 parity error, 3 framing error,
//           4 break, 5 transmit FIFO empty, 6 transmitter idle, 7 an error in the FIFO
//   6  MSR  modem status. There are no modem lines: CTS, DSR and DCD read as on, as in
//           QEMU; in loopback they follow RTS, DTR and OUT2 (RI follows OUT1)
//   7  SCR  scratch register
//
// Serial line: a bit lasts 16 x divisor clock cycles; a divisor of 0 stops the port. The
// divisor starts at 1, so a program that never sets it gets the fastest rate.
// Each FIFO holds 16 characters, or 1 with the FIFOs off (FCR bit 0 = 0), like the 16450.
// A character written while the transmit FIFO is full is lost; one received while the
// receive FIFO is full is lost and sets the overrun bit.
//
// Interrupts (irq, a level for the interrupt controller), most important first:
//   line status     an error bit in LSR is set; reading LSR clears them
//   received data   the receive FIFO has reached its trigger level; or, with the FIFOs on,
//                   characters have waited for 4 character times (timeout). Cleared by
//                   reading RBR until the condition is gone
//   transmit empty  the transmit FIFO has become empty, or the interrupt was just enabled
//                   while it is empty. Cleared by reading IIR while IIR shows it, or by
//                   writing THR (the rule QEMU and Linux use)
// OUT2 does not gate irq, as in QEMU.
//
// Bus: one access per cycle. A read takes effect (RBR, LSR, IIR) at the clock edge where
// re = 1; rdata shows the register at addr in that cycle, so the SoC captures it at the
// same edge (like the CLINT). The SoC makes every device access happen exactly once.
module uart16550 (
  input            clk,
  input            reset,
  input            we,           // write the register at addr at this edge
  input            re,           // read it at this edge (reading RBR, LSR or IIR acts)
  input      [2:0] addr,         // register index (byte offset / 4)
  input      [7:0] wdata,
  output reg [7:0] rdata,
  output           irq,
  output           tx,           // serial out, 1 when idle
  input            rx            // serial in
);

  // ---------------- registers ----------------
  reg  [3:0] ier;
  reg  [7:0] lcr, scr, dll, dlm;
  reg  [4:0] mcr;
  reg        fifo_en;
  reg  [1:0] rx_trig;
  reg        lsr_oe, lsr_pe, lsr_fe, lsr_bi;   // stay set until LSR is read
  reg        thre_ip;                          // transmit-empty interrupt waiting

  wire       dlab  = lcr[7];
  wire       loop  = mcr[4];
  wire [3:0] wl    = 4'd5 + {2'b00, lcr[1:0]}; // data bits per character
  wire [4:0] depth = fifo_en ? 5'd16 : 5'd1;

  // ---------------- FIFOs (data is not reset; it is only read while present) ----------------
  reg  [7:0] txf [0:15];
  reg  [7:0] rxf [0:15];
  reg  [3:0] tx_wp, tx_rp, rx_wp, rx_rp;
  reg  [4:0] tx_cnt, rx_cnt;

  // ---------------- baud rate: tick = 1/16 of a bit ----------------
  reg  [15:0] baud_cnt;
  reg         tick;
  wire [15:0] divisor = {dlm, dll};

  // ---------------- transmitter ----------------
  reg         tx_busy;
  reg  [3:0]  tx_tick;          // ticks spent in the current bit
  reg  [3:0]  tx_left;          // bits of the frame left, the current one included
  reg  [11:0] tx_frame;         // bit 0 is on the line
  wire        tx_line     = tx_busy ? tx_frame[0] : 1'b1;
  wire        tx_pop      = ~tx_busy & (tx_cnt != 5'd0) & (divisor != 16'd0);   // next character
  wire [7:0]  tx_pop_data = txf[tx_rp];                    // (testbenches print it from here)

  // Frame of one character, first bit in bit 0: start bit, data bits, parity, stop bits
  // (the 1s above them). Returns {number of bits, frame}.
  function [15:0] make_frame;
    input [7:0] d;
    input [5:0] l;                     // LCR bits 5:0
    reg   [11:0] f;
    reg   [3:0]  n;
    reg          p;
    integer      i;
    begin
      n = 4'd5 + {2'b00, l[1:0]};
      f = 12'hfff;
      f[0] = 1'b0;
      p = 1'b0;
      for (i = 0; i < 8; i = i + 1)
        if (i < n) begin
          f[i + 1] = d[i];
          p = p ^ d[i];
        end
      // even parity (l[4] = 1) makes the number of ones even; stick parity sends ~l[4]
      if (l[3]) f[n + 4'd1] = l[5] ? ~l[4] : (l[4] ? p : ~p);
      make_frame = {4'd1 + n + {3'd0, l[3]} + (l[2] ? 4'd2 : 4'd1), f};
    end
  endfunction

  wire [15:0] next_frame = make_frame(tx_pop_data, lcr[5:0]);

  // ---------------- receiver ----------------
  reg  [1:0] rx_sync;                          // the line comes from outside: synchronize it
  wire       rx_in = loop ? tx_line : rx_sync[1];
  reg        rx_busy;
  reg        rx_hold;                          // after a break: wait until the line is 1
  reg  [3:0] rx_wait;                          // ticks until the next sample
  reg  [3:0] rx_idx;                           // 0 start bit, 1..wl data, then parity, stop
  reg  [7:0] rx_data;
  reg        rx_perr;                          // parity error in this character
  reg        rx_zero;                          // every bit so far was 0 (break)
  reg  [9:0] rx_idle;                          // ticks without receive activity
  reg        rx_tout;                          // character timeout

  wire [3:0] par_idx  = wl + 4'd1;
  wire [3:0] stop_idx = wl + 4'd1 + {3'd0, lcr[3]};
  wire       rx_sample = tick & rx_busy & (rx_wait == 4'd0);
  wire       rx_stop   = rx_sample & (rx_idx == stop_idx);
  wire       rx_par_exp = lcr[5] ? ~lcr[4] : (lcr[4] ? ^rx_data : ~^rx_data);
  wire [2:0] rx_bit     = rx_idx[2:0] - 3'd1;  // data bit being sampled (rx_idx 1..8 -> 0..7)

  // ---------------- bus decode ----------------
  wire wr_thr = we & (addr == 3'd0) & ~dlab;
  wire rd_rbr = re & (addr == 3'd0) & ~dlab;
  wire wr_ier = we & (addr == 3'd1) & ~dlab;
  wire rd_iir = re & (addr == 3'd2);
  wire wr_fcr = we & (addr == 3'd2);
  wire rd_lsr = re & (addr == 3'd5);
  wire fifo_flip = wr_fcr & (wdata[0] != fifo_en);     // switching the FIFOs empties them
  wire rx_clear  = wr_fcr & (wdata[1] | fifo_flip);
  wire tx_clear  = wr_fcr & (wdata[2] | fifo_flip);

  wire tx_push = wr_thr & (tx_cnt < depth) & ~tx_clear;
  wire tx_pop_ok = tx_pop & ~tx_clear;
  wire rx_pop  = rd_rbr & (rx_cnt != 5'd0) & ~rx_clear;
  wire rx_room = (rx_cnt < depth) | rx_pop;
  wire rx_push = rx_stop & rx_room & ~rx_clear;
  wire rx_over = rx_stop & ~rx_room;
  wire rx_brk  = rx_stop & rx_zero & ~rx_in;           // all bits 0, the stop bit too
  wire rx_ferr = rx_stop & ~rx_in;

  // ---------------- interrupts ----------------
  reg  [4:0] trig_level;
  always @(*)
    case (rx_trig)
      2'd0: trig_level = 5'd1;
      2'd1: trig_level = 5'd4;
      2'd2: trig_level = 5'd8;
      default: trig_level = 5'd14;
    endcase
  wire rda     = (rx_cnt != 5'd0) & (fifo_en ? (rx_cnt >= trig_level) : 1'b1);
  wire ip_rls  = ier[2] & (lsr_oe | lsr_pe | lsr_fe | lsr_bi);
  wire ip_rda  = ier[0] & rda;
  wire ip_cto  = ier[0] & fifo_en & rx_tout & (rx_cnt != 5'd0);
  wire ip_thre = ier[1] & thre_ip;
  reg  [3:0] iir_id;
  always @(*)
    if      (ip_rls)  iir_id = 4'b0110;
    else if (ip_rda)  iir_id = 4'b0100;
    else if (ip_cto)  iir_id = 4'b1100;
    else if (ip_thre) iir_id = 4'b0010;
    else              iir_id = 4'b0001;            // nothing pending
  assign irq = ip_rls | ip_rda | ip_cto | ip_thre;

  // ---------------- register reads ----------------
  wire       thre = (tx_cnt == 5'd0);
  wire       temt = thre & ~tx_busy;
  wire [7:0] lsr  = {fifo_en & (lsr_pe | lsr_fe | lsr_bi), temt, thre,
                     lsr_bi, lsr_fe, lsr_pe, lsr_oe, rx_cnt != 5'd0};
  wire [7:0] msr  = loop ? {mcr[3], mcr[2], mcr[0], mcr[1], 4'd0} : 8'hb0;
  always @(*)
    case (addr)
      3'd0: rdata = dlab ? dll : ((rx_cnt != 5'd0) ? rxf[rx_rp] : 8'd0);
      3'd1: rdata = dlab ? dlm : {4'd0, ier};
      3'd2: rdata = {fifo_en, fifo_en, 2'b00, iir_id};
      3'd3: rdata = lcr;
      3'd4: rdata = {3'd0, mcr};
      3'd5: rdata = lsr;
      3'd6: rdata = msr;
      default: rdata = scr;
    endcase

  // ---------------- state ----------------
  always @(posedge clk) begin
    if (tx_push) txf[tx_wp] <= wdata;
    if (rx_push) rxf[rx_wp] <= rx_data;

    if (reset) begin
      ier <= 4'd0;  lcr <= 8'd0;  mcr <= 5'd0;  scr <= 8'd0;
      dll <= 8'd1;  dlm <= 8'd0;
      fifo_en <= 1'b0;  rx_trig <= 2'd0;
      lsr_oe <= 1'b0;  lsr_pe <= 1'b0;  lsr_fe <= 1'b0;  lsr_bi <= 1'b0;
      thre_ip <= 1'b0;
      tx_wp <= 4'd0;  tx_rp <= 4'd0;  tx_cnt <= 5'd0;
      rx_wp <= 4'd0;  rx_rp <= 4'd0;  rx_cnt <= 5'd0;
      baud_cnt <= 16'd0;  tick <= 1'b0;
      tx_busy <= 1'b0;  tx_tick <= 4'd0;  tx_left <= 4'd0;  tx_frame <= 12'hfff;
      rx_sync <= 2'b11;  rx_busy <= 1'b0;  rx_hold <= 1'b0;  rx_wait <= 4'd0;
      rx_idx <= 4'd0;  rx_data <= 8'd0;  rx_perr <= 1'b0;  rx_zero <= 1'b0;
      rx_idle <= 10'd0;  rx_tout <= 1'b0;
    end else begin
      // ---- registers written by software ----
      if (we) begin
        case (addr)
          3'd0: if (dlab) dll <= wdata;
          3'd1: if (dlab) dlm <= wdata; else ier <= wdata[3:0];
          3'd2: begin fifo_en <= wdata[0]; rx_trig <= wdata[7:6]; end
          3'd3: lcr <= wdata;
          3'd4: mcr <= wdata[4:0];
          3'd7: scr <= wdata;
          default: ;
        endcase
      end

      // ---- baud rate ----
      if (divisor == 16'd0) begin
        baud_cnt <= 16'd0;
        tick     <= 1'b0;
      end else if (baud_cnt + 16'd1 >= divisor) begin
        baud_cnt <= 16'd0;
        tick     <= 1'b1;
      end else begin
        baud_cnt <= baud_cnt + 16'd1;
        tick     <= 1'b0;
      end

      // ---- transmit FIFO ----
      if (tx_clear) begin
        tx_wp  <= 4'd0;
        tx_rp  <= 4'd0;
        tx_cnt <= 5'd0;
      end else begin
        if (tx_push)   tx_wp <= tx_wp + 4'd1;
        if (tx_pop_ok) tx_rp <= tx_rp + 4'd1;
        tx_cnt <= tx_cnt + {4'd0, tx_push} - {4'd0, tx_pop_ok};
      end

      // ---- transmitter: one frame at a time ----
      if (tx_pop_ok) begin
        tx_busy  <= 1'b1;
        tx_tick  <= 4'd0;
        tx_left  <= next_frame[15:12];
        tx_frame <= next_frame[11:0];
      end else if (tx_busy && tick) begin
        tx_tick <= tx_tick + 4'd1;
        if (tx_tick == 4'd15) begin              // 16 ticks: the bit is over
          tx_frame <= {1'b1, tx_frame[11:1]};
          tx_left  <= tx_left - 4'd1;
          if (tx_left == 4'd1) tx_busy <= 1'b0;
        end
      end

      // ---- transmit-empty interrupt ----
      if (wr_ier && wdata[1] != ier[1])
        thre_ip <= wdata[1] & thre;               // enabled while empty: at once
      else if (wr_thr)
        thre_ip <= 1'b0;
      else if (tx_clear || (tx_pop_ok && tx_cnt == 5'd1 && !tx_push))
        thre_ip <= 1'b1;                          // the FIFO has just become empty
      else if (rd_iir && iir_id == 4'b0010)
        thre_ip <= 1'b0;

      // ---- receiver ----
      rx_sync <= {rx_sync[0], rx};
      if (tick) begin
        if (!rx_busy) begin
          if (rx_hold) begin
            if (rx_in) rx_hold <= 1'b0;
          end else if (!rx_in) begin             // a falling edge: perhaps a start bit
            rx_busy <= 1'b1;
            rx_wait <= 4'd7;                     // sample in the middle of the bit
            rx_idx  <= 4'd0;
            rx_data <= 8'd0;
            rx_perr <= 1'b0;
            rx_zero <= 1'b1;
          end
        end else if (rx_wait != 4'd0) begin
          rx_wait <= rx_wait - 4'd1;
        end else begin                           // a sample
          rx_wait <= 4'd15;
          rx_idx  <= rx_idx + 4'd1;
          if (rx_idx == 4'd0) begin
            if (rx_in) rx_busy <= 1'b0;          // too short: not a start bit
          end else if (rx_idx <= wl) begin
            rx_data[rx_bit] <= rx_in;
            if (rx_in) rx_zero <= 1'b0;
          end else if (rx_idx == par_idx && lcr[3]) begin
            rx_perr <= (rx_in != rx_par_exp);
            if (rx_in) rx_zero <= 1'b0;
          end else begin                         // stop bit: the character is complete
            rx_busy <= 1'b0;
            rx_hold <= ~rx_in;
          end
        end
      end

      // ---- receive FIFO ----
      if (rx_clear) begin
        rx_wp  <= 4'd0;
        rx_rp  <= 4'd0;
        rx_cnt <= 5'd0;
      end else begin
        if (rx_push) rx_wp <= rx_wp + 4'd1;
        if (rx_pop)  rx_rp <= rx_rp + 4'd1;
        rx_cnt <= rx_cnt + {4'd0, rx_push} - {4'd0, rx_pop};
      end

      // ---- character timeout: 4 characters of 10 bits ----
      if (rx_clear || rx_push || rx_pop || rx_cnt == 5'd0) begin
        rx_idle <= 10'd0;
        rx_tout <= 1'b0;
      end else if (tick) begin
        if (rx_idle == 10'd639) rx_tout <= 1'b1;
        else                    rx_idle <= rx_idle + 10'd1;
      end

      // ---- line status: reading LSR clears it; a new event in the same cycle wins ----
      if (rd_lsr) begin
        lsr_oe <= 1'b0;
        lsr_pe <= 1'b0;
        lsr_fe <= 1'b0;
        lsr_bi <= 1'b0;
      end
      if (rx_over)                lsr_oe <= 1'b1;
      if (rx_stop && rx_perr)     lsr_pe <= 1'b1;
      if (rx_ferr && !rx_brk)     lsr_fe <= 1'b1;
      if (rx_brk)                 lsr_bi <= 1'b1;
    end
  end

  assign tx = lcr[6] ? 1'b0 : (loop ? 1'b1 : tx_line);

endmodule
