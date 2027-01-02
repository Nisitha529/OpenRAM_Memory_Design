#!/bin/bash
# Simulation runner.
#   sim/run.sh l1d              unit test: random traffic into L1D + DRAM (write-through), with lines
#                               dropped as the accelerator's DMA writes them (coherent DMA)
#   sim/run.sh divider          unit test: random divides, some dropped halfway
#   sim/run.sh uart             unit test: the 16550 UART (registers, serial lines, FIFOs, interrupts)
#   sim/run.sh plic             unit test: the PLIC against a model, with 2 and with 31 sources
#   sim/run.sh params           the core's parameters: unit test at 32 and 64 bits, a program on a
#                               core with other values, and the values that must stop the build
#   sim/run.sh systolic [N]     unit test: N x N systolic array (default 16)
#   sim/run.sh accel [N]        unit test: matmul accelerator with an N x N array (default 8)
#   sim/run.sh rust [full]      the bare-metal Rust program (sw/rust, milestone 3) on the cached SoC:
#                               console, a typed line by interrupt, a RAM test (quick: 1 MB in both
#                               modes; full: all 64 MB, about 10 minutes in Verilator)
#   sim/run.sh rust-accel [full] the bare-metal Rust test of the accelerator's registers (the driver's
#                               register code, milestone 8) on the cached SoC: products by DMA and through
#                               registers, with polling and interrupts, wrong requests, stopped jobs
#                               (quick: 66 sizes, seconds; full: all 4096 sizes, about 7 minutes)
#   sim/run.sh harness [opts]   the dedicated Verilator program (sim/harness/): the SoC from its boot
#                               ROM, memory and console in C++; options as in sim/harness/main.cpp, e.g.
#                               --load 0x80000000 ../sw/rust_demo_quick.hex --input -  (paths from sim/)
#                               ACCEL=1: with the real accelerator (slower; an empty one by default)
#   sim/run.sh linux [Image]    milestone 4: boot Linux (sw/linux/build.sh builds it, default
#                               /data/buildroot/output/images/Image) on the harness, log in as root,
#                               run a few commands; passes when the shell answers (about 4 minutes)
#   sim/run.sh linux-rust       milestone 7: boot the kernel with Rust (sw/linux/build_rust.sh builds it), load
#                               the Rust sample modules with insmod; passes when they have run
#   sim/run.sh linux-matmul     milestone 8: the same kernel with the real accelerator: load its Rust driver
#                               (sw/linux/matmul), multiply random matrices of every size in every way the
#                               driver has, unload it
#   sim/run.sh linux-matmul busy   milestone 9: the same, but with DMA only, and while four other programs
#                               use the accelerator, the caches and the memory (matmul_busy.sh)
#   sim/run.sh linux-mmu [n]    milestone 6: boot OpenSBI and Linux with virtual memory (sw/linux/build.sh
#                               mmu builds them into /data/buildroot/output-mmu/images) n times
#                               (default 1), log in, run a few commands; passes when the shell answers
#   sim/run.sh ideal  <prog>    core with perfect memories
#   sim/run.sh cached <prog>    core + L1I + L1D + L2 + DRAM
#   sim/run.sh official [name]  official RISC-V tests: all, one suite (rv32ui) or one test (rv32ui/add)
#   sim/run.sh spike [name]     run programs on the core and on the Spike simulator, and compare every
#                               instruction: all, one program (test_trap), one suite (rv32mi) or one test
#                               (rv32mi/csr). Needs Spike: sim/build_spike.sh builds it
#   sim/run.sh random [n] [s]   n random programs from seed s, compared with Spike in the same way
#                               (default 200 from seed 1)
#   sim/run.sh all              all of the above except the array and accelerator unit tests: every
#                               program in both modes + register compare, then test_matmul and
#                               test_dma (accelerator, coherent DMA) on the cached SoC, the quick Rust
#                               programs and the official tests
#   sim/run.sh gl-ideal  <prog> gate-level core netlist (from OpenLane), perfect memories
#   sim/run.sh gl-cached <prog> gate-level core netlist inside the cache hierarchy
#   sim/run.sh gl-all           both programs in both gate-level modes
#   sim/run.sh gl-accel         accelerator unit test on its OpenLane netlist (ACCEL_NETLIST=...)
#     NETLIST=<file.nl.v> picks the netlist (default: newest OpenLane run)
#   SIM=icarus|verilator picks the simulator for ideal, cached and all. Default: Icarus
#     for the short programs, Verilator for test_matmul (see pick_sim below)
#   STALL=<percent> random pipeline stalls for ideal (default 0)
#   PARAMS="NAME=value ..." core parameters for ideal and cached, in decimal: HART_ID, RESET_PC,
#     MTVEC_RESET, EN_M, EN_A, EN_U, EN_S, EN_TRACE (see rtl/core/riscv_module.v). The programs expect the defaults.
#   SPIKE=<file> the Spike program (default /data/spike/install/bin/spike)
#   MAX_CYCLES=<n> simulation timeout (default 500000)
#   MEM_BITS=<n> RAM the testbench models, 2^n bytes from 0x8000_0000 (default 18: 256 KB, enough
#     for the test programs; 26 models all 64 MB)
#   UART_RX=<file> characters to type into the UART once the program listens (tb_soc +uart_rx)
#   SRAM_TECH=scn4m_subm|sky130|ff selects the cache memories (see below)
# <prog> is a test name from sw/ (test_core, test_mem, test_bytes, test_muldiv, test_csr, test_trap,
# test_atomic, test_fencei, test_irq, test_fault, test_devices, test_user, test_super, test_vm;
# test_matmul and test_dma only cached: they need the accelerator, test_dma with MEM_BITS=20).
set -e
cd "$(dirname "$0")"
ROOT=..
BUILD=build
mkdir -p $BUILD

CORE=$(ls $ROOT/rtl/core/*.v | grep -vE '/(imem|dmem|top_module)\.v$')
# The SoC's address map and the devices the testbench with perfect memories needs as well
DEVICES="$ROOT/rtl/soc/addr_map.v $ROOT/rtl/soc/devices.v $ROOT/rtl/soc/clint.v $ROOT/rtl/soc/plic.v $ROOT/rtl/soc/uart16550.v \
  $ROOT/rtl/soc/bootrom.v"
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
# (l2_use_array and l1d_tag_array are always flip-flops, in rtl/mem/: the L1D's tag array has the
# drop port for coherent DMA, which an SRAM macro cannot have; build_tb takes rtl/mem/*.v)
L1I="$ROOT/cache/output/l1i/l1i.v $(sram l1i_tag_array)"
L1D="$ROOT/cache/output/l1d/l1d.v"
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
    "")        case $1 in test_matmul|rust_*) have_verilator && { echo verilator; return; } ;; esac
               echo icarus ;;
    *)         echo "unknown SIM=$SIM (icarus or verilator)" >&2; exit 1 ;;
  esac
}

build_prog() { make -s -C $ROOT/sw "$1.hex" >/dev/null; }

run_l1d() {
  iverilog -g2005 -o $BUILD/tb_l1d.vvp tb_l1d.v models/dram.v $ROOT/rtl/mem/ff_ram_1r1w.v $ROOT/rtl/mem/l1d_tag_array.v \
    $L1D $L1DATA
  (cd $BUILD && vvp -n tb_l1d.vvp) | quiet | tee $BUILD/l1d.log
  grep -q '^PASS' $BUILD/l1d.log
}

# Build tb_soc for a mode (ideal or cached); TB is then the command to run it from $BUILD.
# TAG keeps a build with other PARAMS apart from the ordinary one; another MEM_BITS gets its own.
build_tb() {  # mode sim
  over=""
  tag=${TAG:-}
  [ "${MEM_BITS:-18}" != 18 ] && tag="${tag}_mem${MEM_BITS}"
  for p in ${PARAMS:-}; do
    if [ $2 = verilator ]; then over="$over -G$p"; else over="$over -Ptb_soc.$p"; fi
  done
  if [ $1 = ideal ]; then
    defs=-DIDEAL
    srcs="tb_soc.v $DEVICES $CORE"
  else
    defs=
    srcs="tb_soc.v models/dram.v $ROOT/rtl/soc/*.v $ROOT/rtl/mem/*.v $ROOT/rtl/accel/*.v $CORE $L1I $L1D $L1DATA $L2"
  fi
  defs="$defs -DMEM_BITS=${MEM_BITS:-18}"
  if [ $2 = verilator ]; then
    # Lint warnings are off here: this is for speed, OpenLane lints the RTL
    verilator --binary --timing -O3 -j 0 $defs $over --top-module tb_soc --x-assign fast --x-initial fast \
      -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD -CFLAGS "-O3 -march=native" \
      -Mdir $BUILD/verilator_$1$tag -o tb $srcs > $BUILD/verilator_$1$tag.log 2>&1 \
      || { tail -20 $BUILD/verilator_$1$tag.log; exit 1; }
    TB=./verilator_$1$tag/tb
  else
    iverilog -g2005 $defs $over -o $BUILD/tb_$1$tag.vvp $srcs
    TB="vvp -n tb_$1$tag.vvp"
  fi
}

run_prog() {  # mode prog
  mode=$1; prog=$2
  sim=$(pick_sim $prog)
  build_prog $prog
  build_tb $mode $sim
  echo "Sim     : $sim"
  rx=""
  [ -n "${UART_RX:-}" ] && rx="+uart_rx=$(realpath "$UART_RX")"
  (cd $BUILD && $TB +prog=../$ROOT/sw/$prog.hex +regs=${prog}_$mode.regs +stall=${STALL:-0} \
    +max_cycles=${MAX_CYCLES:-500000} $rx) | quiet | tee $BUILD/${prog}_$mode.log
  grep -q '^RESULT  : PASS' $BUILD/${prog}_$mode.log
}

# Official RISC-V tests (sim/riscv-tests/), each run three ways. A test listed in
# known_failures is expected to fail; any other failure, or a listed test that passes,
# makes the command fail. rv32ui, rv32um and rv32ua also run twice with a timer
# interrupt every few hundred cycles (start-up code in riscv-tests/timer/; milestone 2),
# and once more in user mode under virtual memory (rows suite+vm: the official env/v start-up
# code, a small supervisor kernel that pages the test in on demand; milestone 5). env/v
# needs 512 KB, so the testbenches here model that much (MEM_BITS = 19).
TIMER_SUITES="rv32ui rv32um rv32ua"
VM_SUITES="rv32ui rv32um rv32ua"
run_official() {  # [suite | suite/test | suite+vm | suite+vm/test] ...
  T=riscv-tests; LOGS=$BUILD/riscv-tests
  sim=${SIM:-$(have_verilator && echo verilator || echo icarus)}
  MEM_BITS=${MEM_BITS:-19}
  tests=""
  for arg in ${@:-rv32ui rv32um rv32ua rv32mi rv32si rv32ui+vm rv32um+vm rv32ua+vm}; do
    base=${arg/+vm/}; vm=${arg#${base%%/*}}; vm=${vm%%/*}           # vm: "+vm" or ""
    case "$base" in
      */*) [ -f $T/isa/$base.S ] || { echo "no such test: $arg"; return 1; }; tests="$tests $arg" ;;
      *)   [ -d $T/isa/$base ] || { echo "no such suite: $arg"; return 1; }
           tests="$tests $(cd $T/isa && ls $base/*.S | sed "s/\\.S$//; s|/|$vm/|")" ;;
    esac
  done
  plain=$(printf '%s\n' $tests | grep -v '+vm/' || true)
  paged=$(printf '%s\n' $tests | grep '+vm/' | sed 's/+vm//' || true)
  suites=$(printf '%s\n' $plain | cut -d/ -f1 | sort -u | tr '\n' ' ')
  vsuites=$(printf '%s\n' $paged | cut -d/ -f1 | sort -u | tr '\n' ' ')
  timed=$(printf '%s\n' $plain | grep -E "^($(echo $TIMER_SUITES | tr ' ' '|'))/" || true)
  [ -z "$plain" ] || make -s -j "$(nproc)" -C $T SUITES="$suites" >/dev/null
  [ -z "$timed" ] || make -s -j "$(nproc)" -C $T ENV=timer SUITES="$suites" >/dev/null
  [ -z "$paged" ] || make -s -j "$(nproc)" -C $T ENV=v SUITES="$vsuites" >/dev/null

  build_tb ideal $sim;  tb_ideal=$TB
  build_tb cached $sim; tb_cached=$TB
  rm -f $LOGS/*.log
  for how in memory stalls caches timer-stalls timer-caches; do
    case $how in
      memory)       run="$tb_ideal";             dir=riscv-tests;       list=$tests ;;
      stalls)       run="$tb_ideal +stall=30";   dir=riscv-tests;       list=$tests ;;
      caches)       run="$tb_cached";            dir=riscv-tests;       list=$tests ;;
      timer-stalls) run="$tb_ideal +stall=30";   dir=riscv-tests-timer; list=$timed ;;
      timer-caches) run="$tb_cached";            dir=riscv-tests-timer; list=$timed ;;
    esac
    printf '%s\n' $list | { grep -v '+vm/' || true; } | tr / - | (cd $BUILD && xargs -r -P "$(nproc)" -I{} sh -c \
      "$run +prog=$dir/{}.hex +max_cycles=200000 2>&1 | grep -vE ' (Reading|Writing) ' > riscv-tests/{}.$how.log")
    # paged: riscv-tests-v/rv32ui-add.hex, logged as rv32ui+vm-add
    case $how in memory|stalls|caches)
      printf '%s\n' $paged | tr / - | (cd $BUILD && xargs -r -P "$(nproc)" -I{} sh -c \
        "$run +prog=riscv-tests-v/{}.hex +max_cycles=3000000 2>&1 | grep -vE ' (Reading|Writing) ' > riscv-tests/\$(echo {} | sed 's/-/+vm-/').$how.log") ;;
    esac
  done

  echo "Official RISC-V tests ($sim)"
  printf '%-10s %-16s %-16s %-16s %-16s %s\n' "" "perfect memory" "random stalls" "real caches" "timer, stalls" "timer, caches"
  expected=""; surprises=""
  for suite in $(printf '%s\n' $tests | cut -d/ -f1 | uniq); do
    line=$(printf '%-10s' $suite)
    for how in memory stalls caches timer-stalls timer-caches; do
      case $how in timer-*) echo " $TIMER_SUITES " | grep -q " $suite " || { line="$line $(printf '%-16s' -)"; continue; } ;; esac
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
      line="$line $(printf '%-16s' "$pass of $total")"
    done
    echo "$line"
  done
  [ -z "$timed" ] || cat $LOGS/*.timer-*.log | awk '/^RESULT/ {n++} /^Interrupts:/ {s += $2; if ($2 > 0) k++}
      END {printf "Timer interrupts: %d in all, in %d of the %d runs\n", s, k, n}'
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
# The same machine as our core: the same extensions, machine, supervisor and user mode,
# 64 MB at 0x8000_0000, no memory protection, no triggers. Spike gets our own device tree
# (spike_dtb): one hart with the Sv32 MMU and no devices at all, so no timer, and it never
# takes a timer or device interrupt (compare_trace.py skips the core's handlers). Where our
# CLINT, PLIC and UART are, Spike has plain memory. Its boot ROM at 0x1000 holds 5
# instructions that jump to the program; compare_trace.py skips them.
SPIKE_ISA=rv32ima_zicsr_zifencei_zicntr
SPIKE_DTB=$PWD/$BUILD/spike.dtb
SPIKE_OPTIONS="--isa=$SPIKE_ISA --priv=msu --pmpregions=0 --triggers=0 --dtb=$SPIKE_DTB \
  --no-dm --wfi-as-nop -m0x80000000:0x4000000,0x2000000:0x10000,0xc000000:0x4000000,0x10000000:0x1000 \
  -l --log-commits"
export SPIKE SPIKE_OPTIONS

# Without a device tree (--disable-dtb) Spike has no MMU, and the one it makes itself has a
# timer. Ours names the hart, its extensions and the Sv32 MMU; dtc comes with Spike
# (sim/build_spike.sh).
spike_dtb() {
  mkdir -p $BUILD
  cat > $BUILD/spike.dts <<DTS
/dts-v1/;
/ {
  #address-cells = <2>;
  #size-cells = <2>;
  compatible = "ucbbar,spike-bare-dev";
  model = "ucbbar,spike-bare";
  cpus {
    #address-cells = <1>;
    #size-cells = <0>;
    timebase-frequency = <10000000>;
    cpu@0 {
      device_type = "cpu";
      reg = <0>;
      status = "okay";
      compatible = "riscv";
      riscv,isa = "$SPIKE_ISA";
      mmu-type = "riscv,sv32";
    };
  };
  memory@80000000 {
    device_type = "memory";
    reg = <0x0 0x80000000 0x0 0x4000000>;
  };
};
DTS
  "$(dirname "$SPIKE")/dtc" -q -I dts -O dtb -o $SPIKE_DTB $BUILD/spike.dts
}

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
  # Spike counts it in blocks of 5000 instructions, and a trap, an interrupt or a wfi uses up its block.
  limit=$(awk '/exception|interrupt|\(0x10500073\)/ {t++} END {print NR + 5000 * (t + 4)}' $out.memory.trace)
  timeout 120 "$SPIKE" $SPIKE_OPTIONS --instructions=$limit --log=$out.spike $2 > $out.spike.out 2>&1 || true
  for how in memory stalls caches; do
    if python3 ../compare_trace.py $1 $out.$how.trace $out.spike > $out.$how.cmp 2>&1; then rm -f $out.$how.trace; fi
  done
  grep -q DIFFERENT $out.*.cmp || rm -f $out.spike       # these get large
}

need_spike() { have_spike || { echo "$1: $SPIKE not found; sim/build_spike.sh builds it"; return 1; }; spike_dtb; }

run_spike() {  # [program | suite | suite/test] ...    suite+timer: with timer interrupts; suite+vm: env/v
  need_spike "SPIKE   " || return 1
  T=riscv-tests; sim=${SIM:-$(have_verilator && echo verilator || echo icarus)}
  MEM_BITS=${MEM_BITS:-19}                      # env/v needs 512 KB (see run_official)
  list=""
  for arg in ${@:-test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei test_fault test_user test_super test_vm \
                 rv32ui rv32um rv32ua rv32mi rv32si rv32ui+timer rv32um+timer rv32ua+timer rv32ui+vm rv32um+vm rv32ua+vm}; do
    suite=${arg%%[+/]*}; env=p
    case "$arg" in *+timer*) env=timer ;; *+vm*) env=v ;; esac
    if [ -f $ROOT/sw/$arg.S ]; then build_prog $arg; list="$list $arg"
    elif [ -d $T/isa/$suite ]; then
      make -s -j "$(nproc)" -C $T ENV=$env SUITES="$suite" >/dev/null
      case "$arg" in
        */*) list="$list $arg" ;;
        *)   list="$list $(cd $T/isa && ls $suite/*.S | sed "s|^$suite/|$arg/|; s/\.S\$//")" ;;
      esac
    else echo "no such program or suite: $arg"; return 1; fi
  done
  build_trace_tb $sim
  rm -rf $BUILD/spike; mkdir -p $BUILD/spike
  export -f spike_one
  for t in $list; do
    case $t in
      *+timer/*) f=riscv-tests-timer/$(echo ${t/+timer/} | tr / -) ;;
      *+vm/*)    f=riscv-tests-v/$(echo ${t/+vm/} | tr / -) ;;
      */*)       f=riscv-tests/$(echo $t | tr / -) ;;
      *)         f=../$ROOT/sw/$t ;;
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
      for t in $(printf '%s\n' $list | awk -v g="$group" '$0 == g || index($0, g "/") == 1'); do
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
      if (match($0, /[0-9]+ interrupts/)) q += substr($0, RSTART); if (match($0, /[0-9]+ open/)) o += substr($0, RSTART)}
      END {printf "Compared: %d instructions and traps, %d of them traps; %d interrupts, their handlers skipped; %d open values not compared (see compare_trace.py)\n", n, t, q, o}'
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
    iverilog -g2005 $GL_DEFS -DIDEAL -o $BUILD/tb_gl_ideal.vvp tb_soc.v $DEVICES $nl $cells
  else
    iverilog -g2005 $GL_DEFS -o $BUILD/tb_gl_cached.vvp tb_soc.v models/dram.v $ROOT/rtl/soc/*.v $ROOT/rtl/mem/*.v $ROOT/rtl/accel/*.v $nl $cells $L1I $L1D $L1DATA $L2
  fi
  (cd $BUILD && vvp -n tb_gl_$mode.vvp +prog=../$ROOT/sw/$prog.hex) | quiet
}

# The Rust program types sw/rust/input.txt into the UART once it listens, and checks the RAM:
# quick (1 MB, testbench models 2 MB) in both modes, or full (64 MB) on the cached SoC.
run_rust() {  # [full]
  make -s -C $ROOT/sw rust > /dev/null || { echo "RUST    : the program does not build (needs the"\
    "riscv32im-unknown-none-elf target: rustup target add riscv32im-unknown-none-elf)"; return 1; }
  # always with the flip-flop memories: the OpenRAM models would print millions of accesses
  if [ "${1:-}" = full ]; then
    SRAM_TECH=ff MEM_BITS=26 UART_RX=$ROOT/sw/rust/input.txt MAX_CYCLES=${MAX_CYCLES:-1500000000} ./run.sh cached rust_demo
  else
    for m in ideal cached; do
      SRAM_TECH=ff MEM_BITS=21 UART_RX=$ROOT/sw/rust/input.txt MAX_CYCLES=${MAX_CYCLES:-40000000} ./run.sh $m rust_demo_quick \
        || return 1
    done
  fi
}

# The Rust test of the accelerator's registers: quick, or full (all 4096 sizes)
run_rust_accel() {  # [full]
  make -s -C $ROOT/sw rust > /dev/null || { echo "RUST    : the program does not build (see run_rust)"; return 1; }
  if [ "${1:-}" = full ]; then prog=rust_accel; else prog=rust_accel_quick; fi
  SRAM_TECH=ff MAX_CYCLES=${MAX_CYCLES:-1500000000} ./run.sh cached $prog
}

# The dedicated Verilator program: always the flip-flop memories (the OpenRAM models print
# every access), and an empty accelerator unless ACCEL=1 (it would be evaluated every cycle).
build_harness() {
  have_verilator || { echo "the harness needs Verilator 5"; exit 1; }
  if [ "${ACCEL:-0}" = 1 ]; then accel="$ROOT/rtl/accel/*.v"; hdir=harness_accel; else accel="harness/accel_stub.v"; hdir=harness; fi
  verilator --cc --exe --build --savable -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-lint -Wno-style \
    -Wno-TIMESCALEMOD --top-module harness -CFLAGS "-O3 -march=native" -MAKEFLAGS "OPT_FAST=-O3 OPT_SLOW=-O2" -j 0 \
    -Mdir $BUILD/$hdir -o Vharness \
    harness/harness.v "$PWD/harness/main.cpp" $ROOT/rtl/soc/*.v $ROOT/rtl/mem/*.v $accel $CORE \
    $ROOT/cache/output/l1i/l1i.v $ROOT/cache/output/l1d/l1d.v $ROOT/cache/output/l2/l2.v $ROOT/rtl/mem_ff/*.v \
    > $BUILD/$hdir.log 2>&1 || { tail -20 $BUILD/$hdir.log; exit 1; }
  HARNESS=$BUILD/$hdir/Vharness
}

# The harness boots the quick Rust program through the boot ROM, with the typed line
run_harness_check() {
  make -s -C $ROOT/sw rust_demo_quick.hex > /dev/null || return 1
  build_harness
  if $HARNESS --load 0x80000000 $ROOT/sw/rust_demo_quick.hex --input $ROOT/sw/rust/input.txt \
       --max-cycles 40000000 > $BUILD/harness_check.log 2>&1; then
    echo "HARNESS : PASS ($(grep -o 'after [0-9]* cycles.*' $BUILD/harness_check.log))"
  else
    tail -5 $BUILD/harness_check.log; echo "HARNESS : FAIL"; return 1
  fi
}

# Milestone 4: Linux without virtual memory reaches a shell
# Milestone 6: OpenSBI (fw_jump) at 0x8000_0000 takes the device tree from the boot ROM, moves it
# to 0x8220_0000 and starts the kernel at 0x8040_0000 in supervisor mode. "Ten times in a row"
# is run_linux_mmu 10: each boot is a new run of the harness whose memory takes 4 to 7 cycles per
# line, from a random sequence with another seed each time, so that interrupts land elsewhere and
# every boot takes its own path at about the same speed.
run_linux_mmu() {  # [times]
  dir=${LINUX_MMU:-/data/buildroot/output-mmu/images}
  for f in fw_jump.bin Image; do
    [ -f "$dir/$f" ] || { echo "LINUX   : no $dir/$f (sw/linux/build.sh mmu builds it)"; return 1; }
  done
  build_harness
  for i in $(seq 1 $1); do
    if ( set -o pipefail
         $HARNESS --load 0x80000000 "$dir/fw_jump.bin" --load 0x80400000 "$dir/Image" --latency 4 --jitter 4 --seed $i \
           --send-after "login:" 'root\n' --send-after "# " 'uname -a\n' \
           --send-after "# " 'cat /proc/cpuinfo\n' --send-after "# " 'cat /proc/interrupts\n' \
           --send-after "# " 'echo M6 $((6*7))\n' --stop-on "M6 42" --max-cycles 10000000000 \
           2>&1 | tee $BUILD/linux_mmu_$i.log ); then
      echo "LINUX   : boot $i of $1: PASS (the shell answered)"
    else
      echo "LINUX   : boot $i of $1: FAIL"; return 1
    fi
  done
  echo "LINUX   : PASS ($1 boots)"
}

# Milestone 7: the same boot with the kernel that has Rust (sw/linux/build_rust.sh: Linux 6.18.7 built
# with LLVM, rust-rv32-6.18.patch, the Rust samples as modules in the RAM disk). It loads both samples,
# lists them, unloads one, and shows what they printed.
run_linux_rust() {
  fw=${LINUX_MMU:-/data/buildroot/output-mmu/images}/fw_jump.bin
  image=${LINUX_RUST:-/data/rust-kernel/build/arch/riscv/boot/Image}
  for f in "$fw" "$image"; do
    [ -f "$f" ] || { echo "LINUX   : no $f (sw/linux/build.sh mmu, sw/linux/build_rust.sh)"; return 1; }
  done
  build_harness
  if ( set -o pipefail
       $HARNESS --load 0x80000000 "$fw" --load 0x80400000 "$image" \
         --send-after "login:" 'root\n' --send-after "# " 'uname -a\n' \
         --send-after "# " 'insmod /lib/modules/rust_minimal.ko\n' \
         --send-after "# " 'insmod /lib/modules/rust_print.ko\n' --send-after "# " 'lsmod\n' \
         --send-after "# " 'rmmod rust_minimal\n' --send-after "# " 'dmesg | grep -ci rust\n' \
         --send-after "# " 'echo M7 $((6*7))\n' --stop-on "M7 42" --max-cycles 10000000000 \
         2>&1 | tee $BUILD/linux_rust.log ) \
     && grep -q "Rust minimal sample (init)" $BUILD/linux_rust.log \
     && grep -q "Rust minimal sample (exit)" $BUILD/linux_rust.log; then
    echo "LINUX   : PASS (the Rust modules loaded and ran)"
  else
    echo "LINUX   : FAIL"; return 1
  fi
}

# Milestones 8 and 9: the same kernel and the real accelerator. It loads the driver (sw/linux/matmul), runs
# a test, and unloads the driver again. The test is matmul_test (every size in every mode) or, for
# milestone 9, matmul_busy (every size by DMA, while other programs run).
run_linux_matmul() {  # [busy]
  if [ "${1:-}" = busy ]; then
    test=matmul_busy; what="the same with DMA while other programs run"
  else
    test=matmul_test; what="the driver multiplies matrices of every size"
  fi
  log=$BUILD/linux_$test.log
  fw=${LINUX_MMU:-/data/buildroot/output-mmu/images}/fw_jump.bin
  image=${LINUX_RUST:-/data/rust-kernel/build/arch/riscv/boot/Image}
  for f in "$fw" "$image"; do
    [ -f "$f" ] || { echo "LINUX   : no $f (sw/linux/build.sh mmu, sw/linux/build_rust.sh)"; return 1; }
  done
  ACCEL=1 build_harness
  if ( set -o pipefail
       $HARNESS --load 0x80000000 "$fw" --load 0x80400000 "$image" \
         --send-after "login:" 'root\n' --send-after "# " 'insmod /lib/modules/matmul_accel.ko\n' \
         --send-after "# " "$test\\n" --send-after "# " 'cat /proc/interrupts\n' \
         --send-after "# " 'rmmod matmul_accel\n' --send-after "# " 'ls /dev/matmul0\n' \
         --send-after "# " 'echo END $((6*7))\n' --stop-on "END 42" --max-cycles 10000000000 \
         2>&1 | tee $log ) \
     && grep -q "^$test: PASS" $log \
     && grep -q "/dev/matmul0: No such file" $log \
     && ! grep -qE "matmul_accel .*(did not end|failed|without an interrupt)|WARNING:|BUG:|Oops" $log; then
    echo "LINUX   : PASS ($what)"
  else
    echo "LINUX   : FAIL"; return 1
  fi
}

run_linux() {  # [Image]
  image=${1:-/data/buildroot/output/images/Image}
  [ -f "$image" ] || { echo "LINUX   : no kernel image at $image (sw/linux/build.sh builds it)"; return 1; }
  build_harness
  if ( set -o pipefail
       $HARNESS --load 0x80000000 "$image" --send-after "login:" 'root\n' --send-after "# " 'uname -a\n' \
         --send-after "# " 'cat /proc/cpuinfo\n' --send-after "# " 'cat /proc/interrupts\n' \
         --send-after "# " 'echo M4 $((6*7))\n' --stop-on "M4 42" --max-cycles 3000000000 \
         2>&1 | tee $BUILD/linux.log ); then
    echo "LINUX   : PASS (the shell answered)"
  else
    echo "LINUX   : FAIL"; return 1
  fi
}

run_uart() {
  iverilog -g2005 -o $BUILD/tb_uart.vvp tb_uart.v $ROOT/rtl/soc/uart16550.v
  (cd $BUILD && vvp -n tb_uart.vvp) | tee $BUILD/uart.log
  grep -q '^PASS' $BUILD/uart.log
}

run_plic() {  # the SoC's size, then the largest
  iverilog -g2005 -o $BUILD/tb_plic.vvp tb_plic.v $ROOT/rtl/soc/plic.v
  iverilog -g2005 -Ptb_plic.NSRC=31 -Ptb_plic.NCTX=3 -Ptb_plic.PRIO_BITS=5 -o $BUILD/tb_plic31.vvp tb_plic.v $ROOT/rtl/soc/plic.v
  (cd $BUILD && vvp -n tb_plic.vvp && vvp -n tb_plic31.vvp) | tee $BUILD/plic.log
  [ "$(grep -c '^PASS' $BUILD/plic.log)" = 2 ]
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
  # 2. a program that expects other values than the defaults (RESET_PC 0x8000_0100, MTVEC_RESET
  #    0x8000_0200; PARAMS are decimal)
  for mode in ideal cached; do
    PARAMS="RESET_PC=2147483904 MTVEC_RESET=2147484160 HART_ID=3 EN_M=0 EN_A=0 EN_U=0 EN_S=0" run_prog $mode test_params \
      || bad_params="$bad_params test_params($mode)"
  done
  # 3. the boot ROM: a core that starts there, as the SoC does (RESET_PC 0x1000)
  for mode in ideal cached; do
    PARAMS="RESET_PC=4096" run_prog $mode test_boot || bad_params="$bad_params test_boot($mode)"
  done
  # 4. values the core cannot honour must stop the build with their own message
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
EN_U=0 EN_S_needs_EN_U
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
  uart)    run_uart ;;
  rust)    run_rust "${2:-}" ;;
  rust-accel) run_rust_accel "${2:-}" ;;
  harness) shift; build_harness; $HARNESS "$@" ;;
  harness-check) run_harness_check ;;
  linux)   run_linux "${2:-}" ;;
  linux-mmu) run_linux_mmu "${2:-1}" ;;
  linux-rust) run_linux_rust ;;
  linux-matmul) run_linux_matmul "${2:-}" ;;
  plic)    run_plic ;;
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
    run_uart    || bad="$bad uart"
    run_plic    || bad="$bad plic"
    run_params  || bad="$bad params"
    for p in test_core test_mem test_bytes test_muldiv test_csr test_trap test_atomic test_fencei test_irq test_fault test_devices test_user test_super test_vm; do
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
    # coherent DMA: no flush or invalidate, buffers above 256 KB (1 MB modelled), refused addresses
    MEM_BITS=20 run_prog cached test_dma || bad="$bad test_dma"
    # the bare-metal Rust program, with 1 MB of RAM tested (sim/run.sh rust full: all of it)
    if rustup target list --installed 2>/dev/null | grep -q riscv32im-unknown-none-elf; then
      run_rust || bad="$bad rust"
      run_rust_accel || bad="$bad rust-accel"
      if have_verilator; then run_harness_check || bad="$bad harness"; fi
    else echo "RUST    : skipped, no riscv32im-unknown-none-elf target (rustup target add ...)"; fi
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
