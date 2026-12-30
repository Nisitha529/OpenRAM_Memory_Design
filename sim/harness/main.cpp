// main.cpp - the dedicated Verilator program (simulation step 5): the whole SoC (harness.v),
// with the off-chip memory and the console in C++. It is meant for booting large software
// (OpenSBI, Linux): faster than tb_soc and interactive.
//
//   Vharness [options]
//     --load ADDR FILE   put FILE into memory at ADDR (hex, e.g. 0x80000000); FILE is raw binary,
//                        or a .hex file of sw/ (one 32-bit word per line). May be repeated.
//     --input FILE       type the characters of FILE into the UART ("-": the terminal)
//     --max-cycles N     stop after N clock cycles (default: no limit)
//     --stop-on TEXT     stop, as a pass, once the console has printed TEXT (for software that
//                        never writes tohost, such as Linux)
//     --send-after PROMPT TEXT   once the console has printed PROMPT, type TEXT ("\n" = Enter).
//                        May be repeated: the pairs are used in order, each prompt counted from
//                        the previous one, e.g. --send-after "login:" "root\n" --send-after "# " "ls\n"
//     --save FILE        at the end of the run, write the state of everything (SoC, memory, console)
//                        to FILE, e.g. of a booted Linux: --send-after "login:" "root\n" --stop-on "# "
//     --restore FILE     go on from such a state instead of from reset (only with the same build of
//                        this program). --load then replaces parts of the memory, and --input types
//                        at once
//     --sample N         every N cycles, print the fetch PC and the mode to standard error (to see
//                        where long-running software spends its time)
//     --traps C          from cycle C on, print every trap (cause, epc, tval, the mode it came
//                        from) to standard error, at most 100000 of them
//     --latency N        the memory stalls N cycles for each line (default 4)
//     --jitter N --seed S  ... plus 0 to N-1 cycles more for each line, from a random sequence that
//                        S starts: the same speed on average, but interrupts land elsewhere, so
//                        repeated boots take different paths
//     --quiet            no statistics at the end
//
// The SoC starts in its boot ROM at 0x1000, which jumps to 0x8000_0000 with a0 = hart ID and
// a1 = the device tree. What the UART sends goes to standard output. Typed characters go in on
// the UART's rx pin, bit by bit at its rate, one at a time while the receive interrupt is on
// and the receive FIFO is empty (like a person typing). A store of the program's result to
// tohost (0x8003_ff00) ends the run: exit code 0 for 1 (pass), 1 otherwise; 2 = cycle limit.
#include <verilated.h>
#include <verilated_save.h>
#include "Vharness.h"
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <vector>
#include <fcntl.h>
#include <termios.h>
#include <unistd.h>

static const uint32_t RAM_BASE = 0x80000000u, RAM_BYTES = 64u << 20, TOHOST = 0x8003ff00u;
static int LATENCY = 4;                  // cycles the memory stalls for one line (as models/dram.v)
static int JITTER = 0;                   // ... plus 0 .. JITTER-1 more, from a fixed random sequence
static uint32_t SEED = 1;
static std::vector<uint32_t> ram(RAM_BYTES / 4);

static bool load(uint32_t addr, const char* file) {
  FILE* f = fopen(file, "rb");
  if (!f) { perror(file); return false; }
  if (addr < RAM_BASE || addr % 4) { fprintf(stderr, "%s: 0x%08x is not a word in RAM\n", file, addr); return false; }
  uint32_t word = (addr - RAM_BASE) / 4;
  std::string name(file);
  size_t n = 0;
  if (name.size() > 4 && name.compare(name.size() - 4, 4, ".hex") == 0) {
    char line[128];
    while (fgets(line, sizeof line, f))
      if (line[0] != '\n' && line[0] != '\r') {
        if (word + n >= ram.size()) { fprintf(stderr, "%s: too big\n", file); return false; }
        ram[word + n++] = (uint32_t)strtoul(line, nullptr, 16);
      }
    n *= 4;
  } else {
    uint8_t* bytes = reinterpret_cast<uint8_t*>(ram.data()) + (addr - RAM_BASE);   // little-endian host
    int c;
    while ((c = fgetc(f)) != EOF) {
      if (addr - RAM_BASE + n >= RAM_BYTES) { fprintf(stderr, "%s: too big\n", file); return false; }
      bytes[n++] = (uint8_t)c;
    }
  }
  fclose(f);
  fprintf(stderr, "loaded %s: %zu bytes at 0x%08x\n", file, n, addr);
  return true;
}

static struct termios saved_tty;
static bool raw_tty = false;
static void restore_tty() { if (raw_tty) tcsetattr(0, TCSANOW, &saved_tty); }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  uint64_t max_cycles = 0, sample = 0, traps_from = 0, traps_shown = 0, frozen = 0, retired = 0;
  bool watch_traps = false;
  bool quiet = false, from_terminal = false;
  std::string stop_on, recent;              // the console's last characters, to look for stop_on
  std::vector<std::pair<std::string, std::string>> sends;   // --send-after
  size_t next_send = 0;
  std::string since_send;                    // console output since the last send
  std::deque<uint8_t> typed;
  std::vector<std::pair<uint32_t, const char*>> loads;
  const char *save_file = nullptr, *restore_file = nullptr;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    if (a == "--load" && i + 2 < argc) {
      loads.push_back({(uint32_t)strtoul(argv[i + 1], nullptr, 0), argv[i + 2]});
      i += 2;
    } else if (a == "--save" && i + 1 < argc) {
      save_file = argv[++i];
    } else if (a == "--restore" && i + 1 < argc) {
      restore_file = argv[++i];
    } else if (a == "--input" && i + 1 < argc) {
      std::string f = argv[++i];
      if (f == "-") from_terminal = true;
      else {
        FILE* in = fopen(f.c_str(), "rb");
        if (!in) { perror(f.c_str()); return 3; }
        int c;
        while ((c = fgetc(in)) != EOF) typed.push_back((uint8_t)c);
        fclose(in);
      }
    } else if (a == "--traps" && i + 1 < argc) {
      traps_from = strtoull(argv[++i], nullptr, 0);
      watch_traps = true;
    } else if (a == "--jitter" && i + 1 < argc) {
      JITTER = atoi(argv[++i]);
    } else if (a == "--seed" && i + 1 < argc) {
      SEED = (uint32_t)strtoul(argv[++i], nullptr, 0) | 1;
    } else if (a == "--latency" && i + 1 < argc) {
      LATENCY = atoi(argv[++i]);
    } else if (a == "--sample" && i + 1 < argc) {
      sample = strtoull(argv[++i], nullptr, 0);
    } else if (a == "--max-cycles" && i + 1 < argc) {
      max_cycles = strtoull(argv[++i], nullptr, 0);
    } else if (a == "--send-after" && i + 2 < argc) {
      std::string text, raw = argv[i + 2];
      for (size_t k = 0; k < raw.size(); k++)
        if (raw[k] == '\\' && k + 1 < raw.size() && raw[k + 1] == 'n') { text += '\n'; k++; }
        else text += raw[k];
      sends.push_back({argv[i + 1], text});
      i += 2;
    } else if (a == "--stop-on" && i + 1 < argc) {
      stop_on = argv[++i];
    } else if (a == "--quiet") {
      quiet = true;
    } else if (a.rfind("+", 0) == 0) {
      // Verilator's own plusargs
    } else {
      fprintf(stderr, "unknown option %s (see the top of sim/harness/main.cpp)\n", a.c_str());
      return 3;
    }
  }
  if (from_terminal) {
    fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
    if (isatty(0) && tcgetattr(0, &saved_tty) == 0) {
      struct termios t = saved_tty;
      t.c_lflag &= ~(ICANON | ECHO);          // characters at once, the SoC echoes them
      tcsetattr(0, TCSANOW, &t);
      raw_tty = true;
      atexit(restore_tty);
    }
  }

  Vharness* top = new Vharness;
  top->clk = 0;
  top->rst = 1;
  top->uart_rx = 1;
  top->mem_stall = 0;
  top->eval();

  uint64_t cycle = 0, first_cycle = 0;
  int stall_left = 0;
  // typing: the frame being sent (start bit, 8 data bits, stop bit, one bit of rest)
  int tx_bit = -1, tx_left = 0;
  uint16_t tx_frame = 0;
  if (restore_file) {
    VerilatedRestore from;
    from.open(restore_file);
    if (!from.isOpen()) { perror(restore_file); return 3; }
    int64_t own[5];                          // what this loop remembers from cycle to cycle
    from.read(own, sizeof own);
    cycle = first_cycle = own[0];
    stall_left = own[1];
    tx_bit = own[2];
    tx_left = own[3];
    tx_frame = own[4];
    from.read(ram.data(), RAM_BYTES);
    from >> *top;                            // (stops if it is not the same build)
    from.close();
    fprintf(stderr, "restored %s: cycle %llu\n", restore_file, (unsigned long long)cycle);
  }
  for (auto& l : loads)
    if (!load(l.first, l.second)) return 3;
  int exit_code = 2;
  bool done = false;
  uint32_t result = 0;
  auto start = std::chrono::steady_clock::now();

  while (!done && (max_cycles == 0 || cycle - first_cycle < max_cycles)) {
    // ---- before the rising edge: what the memory, the console and the watcher see ----
    bool req = !top->rst && !top->mem_csb && !top->mem_stall;
    uint32_t line = top->mem_addr;
    bool write = !top->mem_web;
    uint32_t din[8];                           // the line to write, as it is at the edge
    for (int w = 0; w < 8; w++) din[w] = top->mem_din[w];
    if (!top->rst && top->uart_pop) {
      putchar(top->uart_byte);
      if (top->uart_byte == '\n') fflush(stdout);
      if (next_send < sends.size()) {
        since_send += (char)top->uart_byte;
        if (since_send.find(sends[next_send].first) != std::string::npos) {
          for (char c : sends[next_send].second) typed.push_back((uint8_t)c);
          since_send.clear();
          next_send++;
        } else if (since_send.size() > 4096) {
          since_send.erase(0, since_send.size() - 1024);
        }
      }
      if (!stop_on.empty()) {
        recent += (char)top->uart_byte;
        if (recent.size() > 4 * stop_on.size() + 64) recent.erase(0, recent.size() - 2 * stop_on.size());
        if (recent.find(stop_on) != std::string::npos) {
          result = 1;                            // counts as a pass
          done = true;
        }
      }
    }
    if (watch_traps && top->dbg_trap && cycle >= traps_from && traps_shown < 100000) {
      traps_shown++;
      fprintf(stderr, "[trap] cycle %llu %s %u epc %08x tval %08x from %c\n", (unsigned long long)cycle,
              top->dbg_int ? "irq" : "exc", top->dbg_cause, top->dbg_epc, top->dbg_tval, "US?M"[top->dbg_priv & 3]);
    }
    frozen += top->dbg_frozen;
    retired += top->dbg_retire;
    if (sample && cycle % sample == 0)
      fprintf(stderr, "[sample] cycle %llu pc %08x mode %c\n", (unsigned long long)cycle, top->dbg_pc,
              "US?M"[top->dbg_priv & 3]);
    if (!top->rst && top->store && top->store_addr == TOHOST) {
      result = top->store_data;
      done = true;
    }

    top->clk = 1;
    top->eval();

    // ---- after the edge: the memory answers, the typed bit changes ----
    if (req) {
      uint32_t* p = &ram[(size_t)line * 8];
      if (write)
        for (int w = 0; w < 8; w++) p[w] = din[w];
      for (int w = 0; w < 8; w++) top->mem_dout[w] = p[w];
      top->mem_stall = 1;
      stall_left = LATENCY;
      if (JITTER > 0) {                        // xorshift
        SEED ^= SEED << 13; SEED ^= SEED >> 17; SEED ^= SEED << 5;
        stall_left += SEED % JITTER;
      }
    } else if (stall_left > 0 && --stall_left == 0) {
      top->mem_stall = 0;
    }
    if (from_terminal && cycle % 4096 == 0) {
      uint8_t buf[64];
      ssize_t got = read(0, buf, sizeof buf);
      for (ssize_t k = 0; k < got; k++) typed.push_back(buf[k]);
    }
    if (tx_bit < 0) {
      if (!typed.empty() && top->uart_listen && top->uart_div != 0) {
        tx_frame = (uint16_t)(0x600 | (typed.front() << 1));   // rest, stop, data, start (bit 0)
        typed.pop_front();
        tx_bit = 0;
        tx_left = 16 * top->uart_div;
        top->uart_rx = tx_frame & 1;
      }
    } else if (--tx_left == 0) {
      if (++tx_bit == 11) {
        tx_bit = -1;
        top->uart_rx = 1;
      } else {
        top->uart_rx = (tx_frame >> tx_bit) & 1;
        tx_left = 16 * top->uart_div;
      }
    }
    // (the design acts on the rising edge only: the new inputs and the falling edge are
    // evaluated together)
    top->clk = 0;
    top->eval();
    cycle++;
    if (cycle == 4) {
      top->rst = 0;
      top->eval();
    }
  }
  fflush(stdout);
  if (done) exit_code = (result == 1) ? 0 : 1;
  double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
  if (!quiet) {
    uint64_t ran = cycle - first_cycle;
    fprintf(stderr, "\n%s after %llu cycles, %.1f s, %.2f million cycles per second\n",
            done ? (result == 1 ? (stop_on.empty() ? "PASS (tohost = 1)" : "PASS (the console printed the text)")
                                : "FAIL (tohost != 1)") : "stopped: cycle limit",
            (unsigned long long)ran, s, ran / s / 1e6);
    if (done && result != 1) fprintf(stderr, "tohost = %u (check %u)\n", result, result >> 1);
    if (ran)
      fprintf(stderr, "%llu instructions (%.2f cycles each); %.1f%% of the cycles waited for a cache\n",
              (unsigned long long)retired, retired ? (double)ran / retired : 0.0, 100.0 * frozen / ran);
  }
  if (save_file) {
    VerilatedSave to;
    to.open(save_file);
    if (!to.isOpen()) { perror(save_file); return 3; }
    int64_t own[5] = {(int64_t)cycle, stall_left, tx_bit, tx_left, tx_frame};
    to.write(own, sizeof own);
    to.write(ram.data(), RAM_BYTES);
    to << *top;
    to.close();
  }
  top->final();
  delete top;
  return exit_code;
}
