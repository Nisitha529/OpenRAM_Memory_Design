#!/bin/bash
# Simulation runner.
#   sim/run.sh l1d              unit test: random traffic into L1D + DRAM (write-through)
#   sim/run.sh divider          unit test: random divides, some dropped halfway
#   sim/run.sh params           the core's parameters: unit test at 32 and 64 bits, a program on a
#                               core with other values, and the values that must stop the build
#   sim/run.sh systolic [N]     unit test: N x N systolic array (default 16)
#   sim/run.sh accel [N]        unit test: matmul accelerator with an N x N array (default 8)
#   sim/run.sh ideal  <prog>    core with perfect memories
#   sim/run.sh cached <prog>    core + L1I + L1D + L2 + DRAM
#   sim/run.sh official [name]  official RISC-V tests: all, one suite (rv32ui) or one test (rv32ui/add)
#   sim/run.sh spike [name]     run programs on the core and on the Spike simulator, and compare every
#                               instruction: all, one program (test_trap), one suite (rv32mi) or one test
#                               (rv32mi/csr). Needs Spike: sim/build_spike.sh builds it
#   sim/run.sh random [n] [s]   n random programs from seed s, compared with Spike in the same way
#                               (default 200 from seed 1)
#   sim/run.sh all              all of the above except the array and accelerator unit tests: every
#                               program in both modes + register compare, then test_matmul
#                               (accelerator) on the cached SoC and the official tests
#   sim/run.sh gl-ideal  <prog> gate-level core netlist (from OpenLane), perfect memories
#   sim/run.sh gl-cached <prog> gate-level core netlist inside the cache hierarchy
#   sim/run.sh gl-all           both programs in both gate-level modes
#   sim/run.sh gl-accel         accelerator unit test on its OpenLane netlist (ACCEL_NETLIST=...)
#     NETLIST=<file.nl.v> picks the netlist (default: newest OpenLane run)
#   SIM=icarus|verilator picks the simulator for ideal, cached and all. Default: Icarus
#     for the short programs, Verilator for test_matmul (see pick_sim below)
#   STALL=<percent> random pipeline stalls for ideal (default 0)
#   PARAMS="NAME=value ..." core parameters for ideal and cached, in decimal: HART_ID, RESET_PC,
#     MTVEC_RESET, EN_M, EN_A, EN_TRACE (see rtl/core/riscv_module.v). The programs expect the defaults.
#   SPIKE=<file> the Spike program (default /data/spike/install/bin/spike)
#   MAX_CYCLES=<n> simulation timeout (default 500000)
#   SRAM_TECH=scn4m_subm|sky130|ff selects the cache memories (see below)
# <prog> is a test name from sw/ (test_core, test_mem, test_bytes, test_muldiv, test_csr, test_trap,
# test_atomic, test_fencei).
set -e
cd "$(dirname "$0")"
ROOT=..
BUILD=build
mkdir -p $BUILD

CORE=$(ls $ROOT/rtl/core/*.v | grep -vE '/(imem|dmem|top_module)\.v$')
# Cache memories (SRAM_TECH):
#   scn4m_subm (default) - OpenRAM 0.35 um macro models (cache/sram/)
#   sky130               - OpenRAM sky130 macro models (cache/sram_sky130/)
#   ff                   - flip-flop arrays used for the sky130 chip (rtl/mem_ff/)
sram() { echo "$SRAMS/$1/$1.v"; }
case "${SRAM_TECH:-scn4m_subm}" in
  scn4m_subm) SRAMS="$ROOT/cache/sram" ;;
  sky130)     SRAMS="$ROOT/cache/sram_sky130" ;;
  ff)         sram() { echo "$ROOT/rtl/mem_ff/$1.v"; } ;;
  *) echo "unknown SRAM_TECH=$SRAM_TECH"; exit 1 ;;
esac
# (l2_use_array is always flip-flops, in rtl/mem/)
L1I="$ROOT/cache/output/l1i/l1i.v $(sram l1i_tag_array)"
L1D="$ROOT/cache/output/l1d/l1d.v $(sram l1d_tag_array)"
L1DATA="$(sram sram_128x32_1r1w)"
L2="$ROOT/cache/output/l2/l2.v $(sram l2_tag_array) $(sram l2_data_array)"

# Gate-level: synthesized core + sky130 standard-cell models (zero-delay functional)
OL_DESIGN=/data/OpenLane/designs/riscv_core
SC_VERILOG=/data/OpenLane/pdks/sky130A/libs.ref/sky130_fd_sc_hd/verilog
latest_netlist() { ls -t $OL_DESIGN/runs/*/final/nl/riscv_module.nl.v 2>/dev/null | head -1; }
GL_DEFS="-DGL -DFUNCTIONAL -DUNIT_DELAY=#0 -DCLK_HALF=12.5"

# The OpenRAM behavioral models print every access; hide those lines
quiet() { grep -vE ' (Reading|Writing) |Not enough words|Verilog \$finish' || true; }

# Both simulators run the same testbench and report the same cycle counts.
#   icarus     shows everything that was never reset or written as x, so it catches
#              missing resets; about 16,000 cycles per second on the cached SoC
#   verilator  over 100 times faster (needs version 5), but such values read as 0
have_verilator() { verilator --version 2>/dev/null | grep -qE '^Verilator ([5-9]|[1-9][0-9])\.'; }
pick_sim() {  # prog
  case "${SIM:-}" in
    icarus)    echo icarus ;;
    verilator) have_verilator || { echo "SIM=verilator needs Verilator 5 or newer" >&2; exit 1; }
               echo verilator ;;
    "")        if [ "$1" = test_matmul ] && have_verilator; then echo verilator; else echo icarus; fi ;;
    *)         echo "unknown SIM=$SIM (icarus or verilator)" >&2; exit 1 ;;
  esac
}

build_prog() { make -s -C $ROOT/sw "$1.hex" >/dev/null; }

run_l1d() {
  iverilog -g2005 -o $BUILD/tb_l1d.vvp tb_l1d.v models/dram.v $ROOT/rtl/mem/ff_ram_1r1w.v $L1D $L1DATA
  (cd $BUILD && vvp -n tb_l1d.vvp) | quiet | tee $BUILD/l1d.log
  grep -q '^PASS' $BUILD/l1d.log
}

# Build tb_soc for a mode (ideal or cached); TB is then the command to run it from $BUILD.
# TAG keeps a build with other PARAMS apart from the ordinary one.
build_tb() {  # mode sim
  over=""
  for p in ${PARAMS:-}; do
    if [ $2 = verilator ]; then over="$over -G$p"; else over="$over -Ptb_soc.$p"; fi
  done
  if [ $1 = ideal ]; then
    defs=-DIDEAL
    srcs="tb_soc.v $CORE"
  else
    defs=
    srcs="tb_soc.v models/dram.v $ROOT/rtl/soc/*.v $ROOT/rtl/mem/*.v $ROOT/rtl/accel/*.v $CORE $L1I $L1D $L1DATA $L2"
  fi
  if [ $2 = verilator ]; then
    # Lint warnings are off here: this is for speed, OpenLane lints the RTL
    verilator --binary --timing -O3 -j 0 $defs $over --top-module tb_soc --x-assign fast --x-initial fast \
      -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD -CFLAGS "-O3 -march=native" \
      -Mdir $BUILD/verilator_$1${TAG:-} -o tb $srcs > $BUILD/verilator_$1${TAG:-}.log 2>&1 \
      || { tail -20 $BUILD/verilator_$1${TAG:-}.log; exit 1; }
    TB=./verilator_$1${TAG:-}/tb
  else
    iverilog -g2005 $defs $over -o $BUILD/tb_$1${TAG:-}.vvp $srcs
    TB="vvp -n tb_$1${TAG:-}.vvp"
  fi
}

run_prog() {  # mode prog
  mode=$1; prog=$2
  sim=$(pick_sim $prog)
  build_prog $prog
  build_tb $mode $sim
  echo "Sim     : $sim"
  (cd $BUILD && $TB +prog=../$ROOT/sw/$prog.hex +regs=${prog}_$mode.regs +stall=${STALL:-0} \
    +max_cycles=${MAX_CYCLES:-500000}) | quiet | tee $BUILD/${prog}_$mode.log
  grep -q '^RESULT  : PASS' $BUILD/${prog}_$mode.log
}

# Official RISC-V tests (sim/riscv-tests/), each run three ways. A test listed in
# known_failures is expected to fail; any other failure, or a listed test that passes,
# makes the command fail.
run_official() {  # [suite | suite/test] ...
  T=riscv-tests; LOGS=$BUILD/riscv-tests
  sim=${SIM:-$(have_verilator && echo verilator || echo icarus)}
  tests=""
  for arg in ${@:-rv32ui rv32um rv32ua rv32mi}; do
    case "$arg" in
      */*) [ -f $T/isa/$arg.S ] || { echo "no such test: $arg"; return 1; }; tests="$tests $arg" ;;
      *)   [ -d $T/isa/$arg ] || { echo "no such suite: $arg"; return 1; }
           tests="$tests $(cd $T/isa && ls $arg/*.S | sed 's/\.S$//')" ;;
    esac
  done
  make -s -j "$(nproc)" -C $T SUITES="$(printf '%s\n' $tests | cut -d/ -f1 | sort -u | tr '\n' ' ')" >/dev/null

  build_tb ideal $sim;  tb_ideal=$TB
  build_tb cached $sim; tb_cached=$TB
  rm -f $LOGS/*.log
  for how in memory stalls caches; do
    case $how in
      memory) run="$tb_ideal" ;;
      stalls) run="$tb_ideal +stall=30" ;;
      caches) run="$tb_cached" ;;
    esac
    printf '%s\n' $tests | tr / - | (cd $BUILD && xargs -P "$(nproc)" -I{} sh -c \
      "$run +prog=riscv-tests/{}.hex +max_cycles=200000 2>&1 | grep -vE ' (Reading|Writing) ' > riscv-tests/{}.$how.log")
  done

  echo "Official RISC-V tests ($sim)"
  printf '%-10s %-18s %-18s %s\n' "" "perfect memory" "random stalls" "real caches"
  expected=""; surprises=""
  for suite in $(printf '%s\n' $tests | cut -d/ -f1 | uniq); do
    line=$(printf '%-10s' $suite)
    for how in memory stalls caches; do
      pass=0; total=0
      for t in $(printf '%s\n' $tests | grep "^$suite/"); do
        total=$((total + 1))
        log=$LOGS/$(echo $t | tr / -).$how.log
        why=$(awk -v t="$t" -v s="$suite/*" -v h="$how" \
          '!/^#/ && ($1 == t || $1 == s) && ($2 == "all" || $2 == h) {$1 = $2 = ""; sub(/^ +/, ""); print; exit}' $T/known_failures)
        if grep -q '^RESULT  : PASS' $log; then
          pass=$((pass + 1))
          [ -z "$why" ] || surprises="$surprises  $t passes now ($how): remove it from known_failures\n"
        elif [ -n "$why" ]; then
          expected="$expected  $t: $why\n"
        else
          surprises="$surprises  $t fails ($how): $(grep -E 'FAIL at|TIMEOUT|MISMATCH' $log | head -1)\n"
        fi
      done
      line="$line $(printf '%-18s' "$pass of $total")"
    done
    echo "$line"
  done
  # one line per reason is enough when a whole suite fails for the same one
  [ -z "$expected" ] || { echo "Expected to fail today:"; printf "$expected" | sort -u | awk -F': ' '
    { split($1, a, "/"); key = a[1] "|" $2; n[key]++; first[key] = $1; suite[key] = a[1]; why[key] = $2; order[key] = NR }
    END { for (k in n) printf "%06d%s: %s\n", order[k], (n[k] > 1 ? suite[k] " (" n[k] " tests)" : first[k]), why[k] }' | sort | cut -c7- | sed 's/^  *//; s/^/  /'; }
  if [ -n "$surprises" ]; then
    echo "NOT AS EXPECTED:"; printf "$surprises"
    echo "OFFICIAL: FAIL"; return 1
  fi
  echo "OFFICIAL: PASS (nothing unexpected)"
}

# Compare the core with Spike, the reference simulator of RISC-V International. Each
# program runs on the core three ways (as in run_official) with the trace port on, and
# once on Spike; compare_trace.py then checks every instruction. The verdict of an official
# test does not matter here: a test for something the core lacks must fail in the same way
# on Spike. Our own programs must also pass. A difference is expected only for a test and
# a mode in known_failures.
SPIKE=${SPIKE:-/data/spike/install/bin/spike}
have_spike() { [ -x "$SPIKE" ]; }
# The same machine as our core: the same extensions, machine mode only, 256 KB at address 0
# (without the device tree there is no boot ROM in it), no memory protection, no triggers
SPIKE_OPTIONS="--isa=rv32ima_zicsr_zifencei_zicntr --priv=m --pmpregions=0 --triggers=0 \
  --disable-dtb --no-dm --wfi-as-nop -m0x0:0x40000 -l --log-commits"
export SPIKE SPIKE_OPTIONS

build_trace_tb() {  # sim: testbenches with the trace port on, in tb_ideal and tb_cached
  PARAMS=EN_TRACE=1 TAG=_trace build_tb ideal $1;  tb_ideal=$TB
  PARAMS=EN_TRACE=1 TAG=_trace build_tb cached $1; tb_cached=$TB
  export tb_ideal tb_cached
}

spike_one() {  # name elf hex (runs in $BUILD)
  out=spike/$(echo $1 | tr / -)
  for how in memory stalls caches; do
    case $how in
      memory) run="$tb_ideal" ;;
      stalls) run="$tb_ideal +stall=30" ;;
      caches) run="$tb_cached" ;;
    esac
    $run +prog=$3 +trace=$out.$how.trace +max_cycles=500000 2>&1 | grep -vE ' (Reading|Writing) ' > $out.$how.log
  done
  # The program ends Spike by writing tohost. The limit only matters if it never does:
  # Spike counts it in blocks of 5000 instructions, and a trap or a wfi uses up its block.
  limit=$(awk '/exception|\(0x10500073\)/ {t++} END {print NR + 5000 * (t + 4)}' $out.memory.trace)
  timeout 120 "$SPIKE" $SPIKE_OPTIONS --instructions=$limit --log=$out.spike $2 > $out.spike.out 2>&1 || true
  for how in memory stalls caches; do
    if python3 ../compare_trace.py $1 $out.$how.trace $out.spike > $out.$how.cmp 2>&1; then rm -f $out.$how.trace; fi
  done
  grep -q DIFFERENT $out.*.cmp || rm -f $out.spike       # these get large
}

need_spike() { have_spike || { echo "$1: $SPIKE not found; sim/build_spike.sh builds it"; return 1; }; }

run_spike() {  # [program | suite | suite/test] ...
  need_spike "SPIKE   " || return 1
  T=riscv-tests; sim=${SIM:-$(have_verilator && echo verilator || echo icarus)}
  list=""
  for arg in ${@:-test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei rv32ui rv32um rv32ua rv32mi}; do
    if [ -f $ROOT/sw/$arg.S ]; then build_prog $arg; list="$list $arg"
    elif [ -d $T/isa/${arg%%/*} ]; then
      make -s -j "$(nproc)" -C $T SUITES="${arg%%/*}" >/dev/null
      case "$arg" in
        */*) list="$list $arg" ;;
        *)   list="$list $(cd $T/isa && ls $arg/*.S | sed 's/\.S$//')" ;;
      esac
    else echo "no such program or suite: $arg"; return 1; fi
  done
  build_trace_tb $sim
  rm -rf $BUILD/spike; mkdir -p $BUILD/spike
  export -f spike_one
  for t in $list; do
    case $t in
      */*) f=riscv-tests/$(echo $t | tr / -) ;;
      *)   f=../$ROOT/sw/$t ;;
    esac
    echo "$t $f.elf $f.hex"
  done | (cd $BUILD && xargs -P "$(nproc)" -L1 bash -c 'spike_one "$@"' _)

  echo "Every instruction compared with Spike ($sim)"
  printf '%-12s %-18s %-18s %s\n' "" "perfect memory" "random stalls" "real caches"
  expected=""; surprises=0
  for group in $(printf '%s\n' $list | sed 's|/.*||' | uniq); do
    line=$(printf '%-12s' $group)
    for how in memory stalls caches; do
      same=0; total=0
      for t in $(printf '%s\n' $list | grep -E "^$group(/|\$)"); do
        total=$((total + 1)); cmp=$BUILD/spike/$(echo $t | tr / -).$how.cmp
        if [ $group = $t ] && ! grep -q '^RESULT  : PASS' ${cmp%.cmp}.log; then
          surprises=$((surprises + 1)); echo "--- $t ($how) does not pass on the core:"; grep -E 'FAIL|TIMEOUT|MISMATCH' ${cmp%.cmp}.log; continue
        fi
        if grep -q 'same as Spike' $cmp; then same=$((same + 1)); continue; fi
        why=$(awk -v t="$t" -v h="$how" '!/^#/ && $1 == t && ($2 == "all" || $2 == h) {$1 = $2 = ""; sub(/^ +/, ""); print; exit}' $T/known_failures)
        if [ -n "$why" ]; then expected="$expected  $t ($how): $why\n"
        else surprises=$((surprises + 1)); [ $surprises -gt 5 ] || { echo "--- $t ($how)"; cat $cmp; }; fi
      done
      line="$line $(printf '%-18s' "$same of $total")"
    done
    echo "$line"
  done
  cat $BUILD/spike/*.cmp | awk '/same as Spike/ {match($0, /\([0-9]+ instr/); n += substr($0, RSTART + 1); match($0, /[0-9]+ traps/); t += substr($0, RSTART);
      if (match($0, /[0-9]+ open/)) o += substr($0, RSTART)} END {printf "Compared: %d instructions and traps, %d of them traps; %d open values not compared (see compare_trace.py)\n", n, t, o}'
  sed -n 's/^TRACE   : \(.*\): same as Spike (\([0-9]*\) .*stopped at \(.*\))$/  \1: compared up to instruction \2; it stops at \3/p' $BUILD/spike/*.cmp | sort -u
  [ -z "$expected" ] || { echo "Expected to differ today:"; printf "$expected"; }
  if [ $surprises -gt 0 ]; then echo "SPIKE   : FAIL ($surprises unexpected differences, logs in sim/$BUILD/spike)"; return 1; fi
  echo "SPIKE   : PASS"
}

run_random() {  # [count] [first seed]
  need_spike "RANDOM  " || return 1
  build_trace_tb ${SIM:-$(have_verilator && echo verilator || echo icarus)}
  (cd $BUILD && python3 ../random_test.py "$@")
}

run_gl() {  # mode prog
  mode=$1; prog=$2
  nl=${NETLIST:-$(latest_netlist)}
  [ -f "$nl" ] || { echo "no gate-level netlist found (run OpenLane first)"; exit 1; }
  echo "Netlist : $nl"
  build_prog $prog
  cells="$SC_VERILOG/primitives.v $SC_VERILOG/sky130_fd_sc_hd.v"
  if [ $mode = ideal ]; then
    iverilog -g2005 $GL_DEFS -DIDEAL -o $BUILD/tb_gl_ideal.vvp tb_soc.v $nl $cells
  else
    iverilog -g2005 $GL_DEFS -o $BUILD/tb_gl_cached.vvp tb_soc.v models/dram.v $ROOT/rtl/soc/*.v $ROOT/rtl/mem/*.v $ROOT/rtl/accel/*.v $nl $cells $L1I $L1D $L1DATA $L2
  fi
  (cd $BUILD && vvp -n tb_gl_$mode.vvp +prog=../$ROOT/sw/$prog.hex) | quiet
}

run_divider() {
  iverilog -g2005 -o $BUILD/tb_divider.vvp tb_divider.v $ROOT/rtl/core/divider.v
  (cd $BUILD && vvp -n tb_divider.vvp) | tee $BUILD/divider.log
  grep -q '^PASS' $BUILD/divider.log
}

run_params() {
  bad_params=""
  # 1. csr.v and the list of legal instructions, at both register widths
  for w in 32 64; do
    iverilog -g2005 -s tb_params -Ptb_params.W=$w -o $BUILD/tb_params_$w.vvp tb_params.v $CORE
    (cd $BUILD && vvp -n tb_params_$w.vvp) | tee $BUILD/params_$w.log
    grep -q '^PASS' $BUILD/params_$w.log || bad_params="$bad_params unit$w"
  done
  # 2. a program that expects other values than the defaults (RESET_PC 0x100, MTVEC_RESET 0x200)
  for mode in ideal cached; do
    PARAMS="RESET_PC=256 MTVEC_RESET=512 HART_ID=3 EN_M=0 EN_A=0" run_prog $mode test_params \
      || bad_params="$bad_params test_params($mode)"
  done
  # 3. values the core cannot honour must stop the build with their own message
  while read value message; do
    if iverilog -g2005 -s riscv_module -Priscv_module.$value -o /dev/null $CORE > $BUILD/params_stop.log 2>&1; then
      echo "FAIL    : $value builds, but it must not"; bad_params="$bad_params $value"
    elif grep -q "ERROR_riscv_module_$message" $BUILD/params_stop.log; then
      echo "PASS    : $value stops the build ($message)"
    else
      echo "FAIL    : $value stops the build for another reason:"; head -3 $BUILD/params_stop.log
      bad_params="$bad_params $value"
    fi
  done <<EOF
DATA_WIDTH=64 DATA_WIDTH_must_be_32
EN_S=1 EN_S_supervisor_mode_is_not_built_yet
EN_U=1 EN_U_user_mode_is_not_built_yet
RESET_PC=258 RESET_PC_must_be_a_multiple_of_4
MTVEC_RESET=513 MTVEC_RESET_must_be_a_multiple_of_4
EOF
  if [ -n "$bad_params" ]; then echo "PARAMS  : FAILED:$bad_params"; return 1; fi
  echo "PARAMS  : PASS"
}

run_systolic() {  # N
  iverilog -g2005 -DN=$1 -o $BUILD/tb_systolic_$1.vvp tb_systolic.v $ROOT/rtl/accel/*.v
  (cd $BUILD && vvp -n tb_systolic_$1.vvp) | grep -v "VCD info"
}

run_accel() {  # N
  iverilog -g2005 -DN=$1 -o $BUILD/tb_matmul_accel_$1.vvp tb_matmul_accel.v models/dram.v $ROOT/rtl/accel/*.v
  (cd $BUILD && vvp -n tb_matmul_accel_$1.vvp) | grep -v "VCD info"
}

run_gl_accel() {
  nl=${ACCEL_NETLIST:-$(ls -t /data/OpenLane/designs/systolic_array/runs/*/final/nl/matmul_accel.nl.v 2>/dev/null | head -1)}
  [ -f "$nl" ] || { echo "no accelerator netlist found (run OpenLane first)"; exit 1; }
  echo "Netlist : $nl"
  iverilog -g2005 -DFUNCTIONAL -DUNIT_DELAY=#0 -DNODUMP -DN=8 -o $BUILD/tb_gl_accel.vvp tb_matmul_accel.v models/dram.v $nl \
    $SC_VERILOG/primitives.v $SC_VERILOG/sky130_fd_sc_hd.v
  (cd $BUILD && vvp -n tb_gl_accel.vvp) | grep -v "VCD info"
}

case "$1" in
  accel)    run_accel "${2:-8}" ;;
  gl-accel) run_gl_accel ;;
  systolic) run_systolic "${2:-16}" ;;
  gl-ideal)  run_gl ideal  "${2:-test_core}" ;;
  gl-cached) run_gl cached "${2:-test_core}" ;;
  gl-all)    for p in test_core test_mem; do run_gl ideal $p; run_gl cached $p; done ;;
  l1d)    run_l1d ;;
  divider) run_divider ;;
  params)  run_params ;;
  official) shift; run_official "$@" ;;
  spike)  shift; run_spike "$@" ;;
  random) shift; run_random "$@" ;;
  ideal)  run_prog ideal  "${2:-test_core}" ;;
  cached) run_prog cached "${2:-test_core}" ;;
  all)
    bad=""
    run_l1d     || bad="$bad l1d"
    run_divider || bad="$bad divider"
    run_params  || bad="$bad params"
    for p in test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei; do
      run_prog ideal  $p || bad="$bad $p(ideal)"
      run_prog cached $p || bad="$bad $p(cached)"
      if diff -q $BUILD/${p}_ideal.regs $BUILD/${p}_cached.regs >/dev/null; then
        echo "REGS    : $p final registers identical in ideal and cached runs"
      else
        echo "REGS    : $p final registers DIFFER:"; diff $BUILD/${p}_ideal.regs $BUILD/${p}_cached.regs || true
        bad="$bad $p(registers)"
      fi
    done
    # accelerator (DMA) vs software: cached SoC only, about 850k cycles
    MAX_CYCLES=3000000 run_prog cached test_matmul || bad="$bad test_matmul"
    run_official || bad="$bad official"
    if have_spike; then
      run_spike      || bad="$bad spike"
      run_random 200 || bad="$bad random"
    else echo "SPIKE   : skipped, $SPIKE not found (sim/build_spike.sh builds it)"; fi
    echo "============================================================"
    if [ -n "$bad" ]; then echo "ALL     : FAILED:$bad"; exit 1; fi
    echo "ALL     : everything passed" ;;
  *) sed -n '2,/^# <prog>/p' "$(basename "$0")"; exit 1 ;;
esac
