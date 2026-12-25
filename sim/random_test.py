#!/usr/bin/env python3
"""Random programs, compared with Spike instruction by instruction.

    sim/run.sh random [count] [first seed]       default: 200 programs from seed 1

run.sh builds the testbenches and starts this script in sim/build. Every program runs
with perfect memory, with random stalls and on the real caches; compare_trace.py checks
each run against Spike. The seed fixes the program, so a failure can be repeated:
sim/run.sh random 1 <seed>. The files of failing programs stay in sim/build/random/.

What the programs do: arithmetic, multiply and divide with a few registers used again
and again (forwarding, stalls), loads and stores of all sizes at addresses that collide
in the caches, atomics, forward branches and jumps, a loop around everything, ecall and
ebreak, CSR reads and writes, illegal instructions, misaligned loads, stores, atomics
and jumps, loads, stores and atomics at addresses with nothing behind them (access
faults), and code that the program writes itself and runs after fence.i. A handler
returns behind every trap. Half of the programs (seeds 2, 3, 6, 7, ...) also run with a
timer interrupt every 200 to 711 cycles; its handler leaves no trace, so compare_trace.py
can skip it and check that the program goes on exactly as on Spike, which never takes
an interrupt. A third of the programs (seeds 3, 6, 9, ...) run under virtual memory: the
start-up code maps the first 256 KB of RAM with 4 KB pages (more pages than a TLB holds,
so the walker is busy, and the timer interrupts walks too), turns on Sv32 and goes on in
supervisor mode, where every machine CSR and every address with nothing behind it traps
(page faults instead of access faults), as on Spike. An ecall at the end, at a known
address, brings it back to machine mode. At the end every program stores its
registers and reads back all its data, so that a wrong store anywhere shows up.
What they avoid, because the core and Spike may differ there: devices (Spike sees plain
memory there), instruction fetches from empty addresses (the handler could not come
back), and reading the cycle counter.

Environment, set by run.sh: tb_ideal, tb_cached, SPIKE, SPIKE_OPTIONS.
"""
import os
import random
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
SW = os.path.join(HERE, "..", "sw")
OUT = "random"                              # in sim/build

RAM = 0x80000000                            # RAM starts here (sw/link.ld)
BASES = {8: RAM + 0x20400, 9: RAM + 0x20C00, 18: RAM + 0x22400, 19: RAM + 0x28800}   # data areas
REACH = 1024                                # no access is further from its base than this
CODE = RAM + 0x18000                        # where programs write code (16 slots of 32 bytes)
SAVE = RAM + 0x30000                        # the interrupt handler's save area
TOHOST = RAM + 0x3FF00
L1, L0 = RAM + 0x36000, RAM + 0x37000       # page tables of the programs under virtual memory
MTIME, MTIMECMP = 0x0200BFF8, 0x02004000     # CLINT
EMPTY = [0x00800000, 0x20000000, 0x50000000, 0x84100000, 0xF0000000]   # nothing there, here or on Spike
LOOP, ADDR = 25, 1                          # loop counter, scratch address
HANDLER = (4, 26, 27)                       # used by the trap handler
FREE = [r for r in range(2, 32) if r not in BASES and r not in HANDLER and r not in (LOOP, ADDR)]

ALU = "add sub sll slt sltu xor srl sra or and".split()
ALU_IMM = "addi slti sltiu xori ori andi slli srli srai".split()
MULDIV = "mul mulh mulhsu mulhu div divu rem remu".split()
AMO = "amoswap.w amoadd.w amoxor.w amoand.w amoor.w amomin.w amomax.w amominu.w amomaxu.w".split()
ILLEGAL = [0x00000000, 0xFFFFFFFF, 0x00200073, 0x10C5A52F, 0x00C5B52F, 0x28C5A52F, 0x00C5853B,
           0x02059513, 0x00010001, 0x7B200073, 0x3405C573]   # 0x00200073: uret, gone from the specification
# opcodes that cannot jump, access memory or reach a CSR, whatever the other bits are
HARMLESS = [0x33, 0x13, 0x3B, 0x1B, 0x53, 0x0B, 0x2B, 0x57, 0x5B, 0x7B, 0x43, 0x37, 0x17]


def program(seed, length=350):
    r = random.Random(seed)
    interrupts = seed // 2 % 2 == 1
    paged = seed % 3 == 0                   # under virtual memory, in supervisor mode
    hot = r.sample(FREE, 4)
    labels, waiting = 0, []                 # waiting: [instructions left, forward label]

    def src():
        if r.random() < 0.6:
            return "x%d" % r.choice(hot)
        return "x%d" % (r.choice(FREE + [0]) if r.random() < 0.95 else r.choice(list(BASES)))

    def dst():
        if r.random() < 0.6:
            return "x%d" % r.choice(hot)
        return "x%d" % (r.choice(FREE) if r.random() < 0.95 else 0)

    def forward(distance):
        nonlocal labels
        labels += 1
        waiting.append([r.randint(1, distance), "f%d" % labels])
        return "f%d" % labels

    def offset(size):
        if r.random() < 0.5:                # near the base; the same words come up often
            return r.randint(-32, 31) * size
        return r.randint(-240, 240) * 4 + r.choice([0] * 9 + [1, 2, 3])

    def alu():
        if r.random() < 0.65:
            return "%s %s, %s, %s" % (r.choice(ALU), dst(), src(), src())
        op = r.choice(ALU_IMM)
        value = r.randint(0, 31) if op in ("slli", "srli", "srai") else \
            r.choice([0, 1, -1, 2047, -2048, r.randint(-2048, 2047)])
        return "%s %s, %s, %d" % (op, dst(), src(), value)

    def memory(ops):
        op = r.choice(ops)
        size = {"b": 1, "h": 2, "w": 4}[op[1]]
        reg = src() if op[0] == "s" else dst()
        return "%s %s, %d(x%d)" % (op, reg, offset(size), r.choice(list(BASES)))

    def atomic():
        where = "addi x%d, x%d, %d" % (ADDR, r.choice(list(BASES)), offset(4))
        there = "(x%d)" % ADDR
        kind = r.random()
        if kind < 0.6:
            out = [where]
            for _ in range(r.choice([1, 1, 2])):
                out.append("%s %s, %s, %s" % (r.choice(AMO), dst(), src(), there))
            return out
        if kind < 0.7:
            return [where, "sc.w %s, %s, %s" % (dst(), src(), there)]
        out = [where, "lr.w %s, %s" % (dst(), there)]
        for _ in range(r.choice([0, 0, 1, 2])):
            out.append(r.choice([alu, alu, lambda: memory(["sw", "sb"]), lambda: "ecall"])())
        sc = lambda: "sc.w %s, %s, %s" % (dst(), src(), there)
        if r.random() < 0.7:
            return out + [sc()]
        away = r.choice([4, -4, 64, 1, 2])  # wrong address or misaligned, then the right one
        out += ["addi x%d, x%d, %d" % (ADDR, ADDR, away), sc()]
        return out + ["addi x%d, x%d, %d" % (ADDR, ADDR, -away), sc()]

    def empty():
        # an access to an address with nothing behind it: an access fault (TRAP-7), or the
        # misalignment if it is also misaligned
        out = ["li x%d, 0x%x" % (ADDR, r.choice(EMPTY))]
        there = "(x%d)" % ADDR
        kind = r.random()
        if kind < 0.7:
            op = r.choice("lb lbu lh lhu lw sb sh sw".split())
            size = {"b": 1, "h": 2, "w": 4}[op[1]]
            reg = src() if op[0] == "s" else dst()
            return out + ["%s %s, %d(x%d)" % (op, reg, offset(size), ADDR)]
        return out + [r.choice(["lr.w %s, %s" % (dst(), there), "sc.w %s, %s, %s" % (dst(), src(), there),
                                "%s %s, %s, %s" % (r.choice(AMO), dst(), src(), there)])]

    def csr():
        name = r.choice(["mscratch" if not interrupts else "mepc"] * 4 + ["mepc", "mtval", "minstret", "instret", "instreth", "misa",
                                            "mhartid", "mstatus", "mcause", "mie", "0x7c0", "0xc00", "0xf14"])
        if name in ("instret", "instreth", "misa", "mhartid", "mie"):
            return ["csrr %s, %s" % (dst(), name)]
        if name == "0xc00":                 # writes to read-only registers
            return ["csrrw %s, 0xc00, %s" % (dst(), src())]
        if name == "0xf14":
            return ["csrrsi %s, 0xf14, %d" % (dst(), r.randint(0, 31))]
        if name == "mstatus":               # MIE only: no interrupts are enabled in mie
            return ["%s %s, mstatus, 8" % (r.choice(["csrrsi", "csrrci"]), dst())]
        if name == "mcause":
            return ["csrrwi %s, mcause, %d" % (dst(), r.randint(0, 15))]
        if name == "minstret":
            return ["csrrw %s, %s, %s" % (dst(), r.choice(["minstret", "minstreth"]), src())]
        if r.random() < 0.6:
            out = ["%s %s, %s, %s" % (r.choice(["csrrw", "csrrs", "csrrc"]), dst(), name, src())]
        else:
            out = ["%s %s, %s, %d" % (r.choice(["csrrwi", "csrrsi", "csrrci"]), dst(), name,
                                      r.choice([0, r.randint(0, 31)]))]
        if r.random() < 0.5:                # read it back at once
            out += ["nop"] * r.choice([0, 0, 1]) + ["csrr %s, %s" % (dst(), name)]
        return out

    def illegal():
        if r.random() < 0.5:
            return ".word 0x%08x" % r.choice(ILLEGAL)
        while True:
            word = r.getrandbits(32) & ~0x7F | r.choice(HARMLESS)
            if word >> 7 & 31 in FREE:
                return ".word 0x%08x" % word

    def code():
        # write a routine with sw / sh / sb, fence.i, call it. The same slots are used again
        # and again, so the L1I often holds an old version that fence.i must throw away.
        rd, rs = r.choice(FREE), r.choice(FREE)
        op = r.choice([0x13, 0x13, 0x33])            # addi, or an ALU operation
        if op == 0x13:
            word = (r.randint(-2048, 2047) & 0xFFF) << 20 | rs << 15 | r.choice([0, 4, 7]) << 12 | rd << 7 | 0x13
        else:
            word = r.choice([0, 0x20]) << 25 | r.choice(FREE) << 20 | rs << 15 | r.choice([0, 7]) << 12 | rd << 7 | 0x33
        slot = CODE + 32 * r.randrange(16)
        out = ["li x5, 0x%x" % slot]
        if r.random() < 0.7:
            out += ["li x6, 0x%x" % word, "sw x6, 0(x5)"]
        else:                               # in pieces
            out += ["li x6, 0x%x" % (word & 0xFFFF), "sh x6, 0(x5)",
                    "li x6, 0x%x" % (word >> 16 & 0xFF), "sb x6, 2(x5)",
                    "li x6, 0x%x" % (word >> 24), "sb x6, 3(x5)"]
        out += ["li x6, 0x00008067", "sw x6, 4(x5)", "fence.i", "jalr x1, 0(x5)"]
        return out

    def step():
        k = r.random()
        if k < 0.015:
            return code()
        if k < 0.34:
            return [alu()]
        if k < 0.37:
            return ["%s %s, %d" % (r.choice(["lui", "auipc"]), dst(), r.getrandbits(20))]
        if k < 0.44:
            return ["%s %s, %s, %s" % (r.choice(MULDIV), dst(), src(), src())]
        if k < 0.57:
            return [memory("lb lbu lh lhu lw lw lw".split())]
        if k < 0.70:
            return [memory("sb sh sw sw".split())]
        if k < 0.77:
            return atomic()
        if k < 0.86:
            return ["%s %s, %s, %s" % (r.choice("beq bne blt bge bltu bgeu".split()), src(), src(), forward(7))]
        if k < 0.88:
            return ["jal %s, %s" % (r.choice(["x0", "x1", dst()]), forward(5))]
        if k < 0.90:                        # jalr: bit 0 is ignored, bit 1 traps
            return ["la x1, " + forward(5),
                    "jalr %s, %d(x1)" % (r.choice(["x0", "x1", dst()]), r.choice([0, 0, 0, 1, 2, 3]))]
        if k < 0.92:
            return [r.choice(["ecall", "ebreak", "ecall"])]
        if k < 0.95:
            return [illegal()]
        if k < 0.985:
            return csr()
        if k < 0.993:
            return empty()
        return [r.choice(["fence", "fence.i", "wfi", "nop"])]

    out = [".section .text.init", ".globl _start", "_start:", "la x5, handler", "csrw mtvec, x5",
           "li x5, 0x1800", "csrs mstatus, x5"]    # MPP after reset is open (the core: 11, Spike: 00)
    if interrupts:                          # the first timer interrupt 100 cycles from now
        out += ["li x5, 0x%x" % SAVE, "csrw mscratch, x5", "li x6, 0x%x" % (r.getrandbits(31) | 1), "sw x6, 8(x5)",
                "li x5, 0x%x" % MTIME, "lw x6, 0(x5)", "addi x6, x6, 100", "li x5, 0x%x" % MTIMECMP,
                "sw x6, 0(x5)", "sw x0, 4(x5)", "li x5, 0x80", "csrw mie, x5", "csrsi mstatus, 8"]
    if paged:                               # identity map of 256 KB, 4 KB pages; on in supervisor mode
        out += ["li x5, 0x%x" % (L1 + 0x200 * 4), "li x6, 0x%x" % ((L0 >> 12) << 10 | 1), "sw x6, 0(x5)",
                "li x5, 0x%x" % L0, "li x6, 0x%x" % ((RAM >> 12) << 10 | 0xCF), "li x7, 64",
                "7:", "sw x6, 0(x5)", "addi x5, x5, 4", "addi x6, x6, 0x400", "addi x7, x7, -1", "bnez x7, 7b",
                "li x5, 0x%x" % (1 << 31 | L1 >> 12), "csrw satp, x5", "sfence.vma",
                "li x5, 0x1888", "csrc mstatus, x5", "li x5, 0x800", "csrs mstatus, x5",   # MPP = S;
                "la x5, 7f", "csrw mepc, x5", "mret", "7:"]   # MIE = MPIE = 0, whatever an interrupt left
    out += ["li x%d, 0x%x" % b for b in BASES.items()]
    for x in FREE:
        out.append("li x%d, %d" % (x, r.choice([0, 1, -1, -2**31, 2**31 - 1, r.getrandbits(32) - 2**31,
                                                r.randint(-50, 50)])))
    out += ["sw %s, %d(x%d)" % (src(), r.randint(-240, 240) * 4, r.choice(list(BASES))) for _ in range(40)]
    out += ["li x%d, %d" % (LOOP, r.randint(1, 3)), "loop:"]
    for _ in range(length):
        out += step()
        for w in waiting:
            w[0] -= 1
        out += [w[1] + ":" for w in waiting if w[0] <= 0]
        waiting = [w for w in waiting if w[0] > 0]
    out += [w[1] + ":" for w in waiting]
    out += ["addi x%d, x%d, -1" % (LOOP, LOOP), "beqz x%d, 1f" % LOOP, "la x1, loop", "jr x1", "1:"]
    out += ["sw x%d, %d(x8)" % (x, 4 * x) for x in range(1, 32)]
    for base in BASES.values():
        out += ["li x5, 0x%x" % (base - REACH), "li x6, 0x%x" % (base + REACH), "1:"]
        out += ["lw x%d, %d(x5)" % (10 + i, 4 * i) for i in range(8)]
        out += ["addi x5, x5, 32", "bne x5, x6, 1b"]
    if paged:                               # back to machine mode (see the handler)
        out += ["end_s: ecall"]
    if interrupts:                          # none after the end: the testbench checks memory then
        out += ["csrci mstatus, 8"]
    out += ["li x5, 0x%x" % TOHOST, "li x6, 1", "sw x6, 0(x5)", "1: j 1b"]
    out += [".balign 4", "handler:"]
    if interrupts:                          # a timer interrupt: the next one, and back with no trace
        out += ["csrrw x4, mscratch, x4", "sw x5, 0(x4)", "sw x6, 4(x4)", "csrr x5, mcause", "bgez x5, 7f",
                "lw x6, 8(x4)", "slli x5, x6, 13", "xor x6, x6, x5", "srli x5, x6, 17", "xor x6, x6, x5",
                "slli x5, x6, 5", "xor x6, x6, x5", "sw x6, 8(x4)", "andi x6, x6, 511", "addi x6, x6, 200",
                # mcause must say machine timer and mtval must be 0; if not, mark a word that the
                # program reads back at the end (Spike never runs this handler, so it stays 0 there)
                "csrr x5, mtval", "bnez x5, 8f", "csrr x5, mcause", "slli x5, x5, 1", "addi x5, x5, -14", "beqz x5, 9f",
                "8:", "li x5, 0x%x" % (BASES[8] - REACH), "sw x4, 0(x5)", "9:",
                "li x5, 0x%x" % MTIME, "lw x5, 0(x5)", "add x6, x6, x5", "li x5, 0x%x" % MTIMECMP, "sw x6, 0(x5)",
                "lw x5, 0(x4)", "lw x6, 4(x4)", "csrrw x4, mscratch, x4", "mret",
                "7:", "lw x5, 0(x4)", "lw x6, 4(x4)", "csrrw x4, mscratch, x4"]
    out += ["csrr x26, mcause", "csrr x27, mtval", "csrr x4, mepc"]
    if seed % 2:
        out += ["csrr x26, mstatus", "sw x27, -1020(x8)"]
    if paged:                               # the ecall at end_s returns to machine mode
        out += ["la x27, end_s", "bne x4, x27, 6f", "li x27, 0x1800", "csrs mstatus, x27", "6:"]
    out += ["addi x4, x4, 4", "csrw mepc, x4", "mret"]
    return "\n".join(out) + "\n"


def run(command, **options):
    return subprocess.run(command, capture_output=True, text=True, timeout=300, **options)


def test(seed):
    """Run one program. Returns (seed, [problem, ...], instructions, traps, stopped early, interrupts)."""
    name = "%s/r%d" % (OUT, seed)
    with open(name + ".S", "w") as f:
        f.write(program(seed))
    build = run(["riscv64-unknown-elf-gcc", "-march=rv32ima", "-mabi=ilp32", "-nostdlib", "-nostartfiles",
                 "-T", SW + "/link.ld", "-o", name + ".elf", name + ".S"])
    if build.returncode:
        return seed, ["seed %d does not assemble:\n%s" % (seed, build.stderr[:500])], 0, 0, 0, 0
    run(["riscv64-unknown-elf-objcopy", "-O", "binary", name + ".elf", name + ".bin"], check=True)
    run([sys.executable, SW + "/bin2hex.py", name + ".bin", name + ".hex"], check=True)

    problems, instructions, traps, early, irqs = [], 0, 0, 0, 0
    ideal, cached = os.environ["tb_ideal"].split(), os.environ["tb_cached"].split()
    for how, command in (("memory", ideal), ("stalls", ideal + ["+stall=%d" % (10 + seed % 60)]), ("caches", cached)):
        trace = "%s.%s" % (name, how)
        log = run(command + ["+prog=%s.hex" % name, "+trace=" + trace, "+max_cycles=300000"]).stdout
        if how == "memory":
            text = open(trace).read()       # Spike's limit: see spike_one in run.sh
            limit = text.count("\n") + 5000 * (text.count("exception") + text.count("interrupt") + text.count("(0x10500073)") + 4)
            run([os.environ["SPIKE"]] + os.environ["SPIKE_OPTIONS"].split() +
                ["--instructions=%d" % limit, "--log=%s.spike" % name, name + ".elf"])
        result = run([sys.executable, HERE + "/compare_trace.py", "seed %d (%s)" % (seed, how), trace, name + ".spike"])
        found = re.search(r"\((\d+) instructions, (\d+) traps", result.stdout)
        taken = re.search(r"(\d+) interrupts", result.stdout)
        if result.returncode or not found:
            problems.append(result.stdout + result.stderr)
        elif not re.search(r"^RESULT  : PASS", log, re.M):
            problems.append("seed %d (%s): same as Spike, but the testbench found a problem\n%s" % (seed, how, log))
        else:
            instructions += int(found[1])
            traps += int(found[2])
            early += "stopped at" in result.stdout
            irqs += int(taken[1]) if taken else 0
    if not problems:
        for ending in "S elf bin hex spike memory stalls caches".split():
            os.remove("%s.%s" % (name, ending))
    return seed, problems, instructions, traps, early, irqs


def main():
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    first = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    os.makedirs(OUT, exist_ok=True)
    jobs = int(os.environ.get("JOBS", os.cpu_count()))
    with ThreadPoolExecutor(jobs) as pool:
        results = list(pool.map(test, range(first, first + count)))
    failed = [r for r in results if r[1]]
    for seed, problems, *_ in failed[:3]:
        print("--- seed %d" % seed)
        print(problems[0].rstrip())
    print("%d random programs (seeds %d to %d), three runs each: %d instructions, %d traps, %d interrupts" %
          (count, first, first + count - 1, sum(r[2] for r in results), sum(r[3] for r in results),
           sum(r[5] for r in results)))
    early = sum(r[4] for r in results)
    if early:
        print("  %d runs were compared only up to a value the specification leaves open" % early)
    if failed:
        print("RANDOM  : FAIL, seeds %s" % " ".join(str(r[0]) for r in failed[:20]))
        return 1
    print("RANDOM  : PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
