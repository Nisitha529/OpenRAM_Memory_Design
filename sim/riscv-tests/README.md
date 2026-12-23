# Official RISC-V tests

Run them with `sim/run.sh official` (all), `sim/run.sh official rv32ui` (one suite) or
`sim/run.sh official rv32ui/jalr` (one test). Each test runs three ways: with a perfect memory, with
random pipeline stalls, and on the SoC with its real caches.

They use the official start-up code in `env/p` unchanged. It installs a trap handler, skips the control
registers the core does not have by catching the trap, and ends each test with `ecall`.

**With a timer interrupt.** `rv32ui`, `rv32um` and `rv32ua` also run a second time, with a timer interrupt
every 150 to 405 cycles (milestone 2). This version uses `timer/riscv_test.h`: the start-up code of `env/p`,
plus a handler that runs before anything else at trap entry. It saves the two registers it needs, sets the
next interrupt in the CLINT and returns, so the test cannot see it. The first interrupt comes 50 cycles
after the test starts. `make ENV=timer` builds this version into `sim/build/riscv-tests-timer`.
`sim/run.sh official` runs it with random stalls and on the real caches, and `sim/run.sh spike` compares
it with Spike.

| Path | What it is |
|---|---|
| `isa/`, `env/`, `LICENSE` | Copied unchanged from [riscv-tests](https://github.com/riscv-software-src/riscv-tests), commit `61d7d4863db26c864aeeb84c8381b614b762085e` (2026-12-11), with its `env` folder from commit `6de71edb142be36319e380ce782c3d1830c65d68`. Only the 32-bit suites this project needs, and the 64-bit files they include. |
| `link.ld` | Ours: places the tests at `0x8000_0000`, where they normally run and where the SoC's RAM starts, and `tohost` at `0x8003_ff00`, where the testbench watches |
| `timer/` | Ours: the start-up code with a timer interrupt (above) |
| `known_failures` | Ours: tests that are expected to fail today, and why |
| `Makefile` | Ours: builds the tests; `make ENV=timer` builds the version with a timer interrupt |

| Suite | Tests | Runs today? |
|---|---|---|
| `rv32ui` | Base instructions | Yes |
| `rv32um` | Multiply and divide | Yes |
| `rv32ua` | Atomics | Yes |
| `rv32mi` | Machine mode: traps and control registers | Yes; `breakpoint` and `pmpaddr` fail (optional features) |
| `rv32si` | Supervisor mode | Needs milestone 5. `env/v` then runs the other suites under virtual memory. |

When a feature makes a listed test pass, `sim/run.sh official` fails until its line is removed from
`known_failures`. That keeps the list honest.
