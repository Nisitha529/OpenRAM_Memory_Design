# Official RISC-V tests

Run them with `sim/run.sh official` (all), `sim/run.sh official rv32ui` (one suite) or
`sim/run.sh official rv32ui/jalr` (one test). Each test runs three ways: with a perfect memory, with
random pipeline stalls, and on the SoC with its real caches.

They use the official start-up code in `env/p` unchanged. It installs a trap handler, skips the control
registers the core does not have by catching the trap, and ends each test with `ecall`.

| Path | What it is |
|---|---|
| `isa/`, `env/`, `LICENSE` | Copied unchanged from [riscv-tests](https://github.com/riscv-software-src/riscv-tests), commit `61d7d4863db26c864aeeb84c8381b614b762085e` (2026-12-11), with its `env` folder from commit `6de71edb142be36319e380ce782c3d1830c65d68`. Only the 32-bit suites this project needs, and the 64-bit files they include. |
| `link.ld` | Ours: places the tests at address 0 and `tohost` where the testbench watches |
| `known_failures` | Ours: tests that are expected to fail today, and why |
| `Makefile` | Ours: builds the tests |

| Suite | Tests | Runs today? |
|---|---|---|
| `rv32ui` | Base instructions | Yes |
| `rv32um` | Multiply and divide | Yes |
| `rv32ua` | Atomics | Yes, and all fail until milestone 2 |
| `rv32mi` | Machine mode: traps and control registers | Yes; `breakpoint` and `pmpaddr` fail (optional features) |
| `rv32si` | Supervisor mode | Needs milestone 5. `env/v` then runs the other suites under virtual memory. |

When a feature makes a listed test pass, `sim/run.sh official` fails until its line is removed from
`known_failures`. That keeps the list honest.
