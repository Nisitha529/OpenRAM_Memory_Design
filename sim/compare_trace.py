#!/usr/bin/env python3
"""Compare the core's trace with Spike's log, instruction by instruction.

    compare_trace.py <name> <core trace> <spike log>

The core trace comes from tb_soc.v (+trace=<file>), the Spike log from
"spike -l --log-commits". Every finished instruction must have the same PC,
instruction bits, register write and memory access, and every trap the same
cause, PC and tval. The first difference ends the comparison, with the
instructions that led to it. Exit code: 0 if the two agree.

Three things may differ without an error, because the specification leaves them open:
  - the cycle counter: Spike has no pipeline, so its cycles are not ours
  - mtval after an ebreak: the core must write 0, Spike writes the PC
  - mvendorid, marchid and mimpid: they name the maker of the core
The script follows such a value through registers, memory and CSRs and does not
compare it or anything computed from it, and it counts what it left out. If a
branch on such a value sends the two different ways, there is nothing left to
compare: the comparison stops there without an error, and says so. It also stops
where a program uses mcountinhibit, an optional register that only Spike has.
"""
import re
import sys
from collections import deque

CYCLE_CSRS = {0xB00, 0xB80, 0xC00, 0xC80}
ID_CSRS = {0xF11, 0xF12, 0xF13}
ALWAYS_OPEN = CYCLE_CSRS | ID_CSRS
MCOUNTINHIBIT = 0x320
MTVAL = 0x343
SHOW = 8                                   # instructions shown before a difference
SPLIT = "a branch on an open value"        # reasons to stop without an error
ABSENT = "mcountinhibit, which the core does not have"

COMMIT = re.compile(r"core +\d+: (\d) 0x([0-9a-f]+) \(0x([0-9a-f]+)\)(.*)")
TRAP = re.compile(r"core +\d+: exception trap_(\w+), epc 0x([0-9a-f]+)")
TVAL = re.compile(r"core +\d+: +tval 0x([0-9a-f]+)")
DISASM = re.compile(r"core +\d+: 0x([0-9a-f]+) \(0x[0-9a-f]+\) (.*)")
REG = re.compile(r" x(\d+) +0x([0-9a-f]+)")
MEM = re.compile(r" mem 0x([0-9a-f]+)(?: 0x([0-9a-f]+))?")


def records(path):
    """Yield ('commit', pc, insn, (rd, value) or None, (addr, data, bytes) or None, text)
    and ('trap', pc, cause name, tval, text)."""
    trap, text = None, ""
    with open(path) as f:
        for line in f:
            if trap:                       # the tval line may follow, or not (Spike: no tval)
                m = TVAL.match(line)
                yield ("trap", trap[0], trap[1], int(m[1], 16) if m else 0, text)
                trap = None
                if m:
                    continue
            m = COMMIT.match(line)
            if m:
                reg = REG.search(m[4])
                mem = MEM.search(m[4])
                yield ("commit", int(m[2], 16), int(m[3], 16),
                       (int(reg[1]), int(reg[2], 16)) if reg else None,
                       (int(mem[1], 16), int(mem[2], 16) if mem[2] else None,
                        len(mem[2]) // 2 if mem[2] else 0) if mem else None, text)
                continue
            m = TRAP.match(line)
            if m:
                trap = (int(m[2], 16), m[1])
                continue
            m = DISASM.match(line)
            if m:
                text = m[2].strip()
    if trap:
        yield ("trap", trap[0], trap[1], 0, text)


class OpenValues:
    """Where values that may differ are now: registers, memory bytes, CSRs."""

    def __init__(self):
        self.regs, self.mem, self.csrs = set(), set(), set(ALWAYS_OPEN)
        self.path = False                  # the last instruction branched on an open value

    def step(self, insn, mem):
        """Update for one instruction. Returns (address open, result or store data open)."""
        op, rd, f3 = insn & 0x7F, insn >> 7 & 31, insn >> 12 & 7
        rs1, rs2 = insn >> 15 & 31 in self.regs, insn >> 20 & 31 in self.regs
        address = data = False
        self.path = (op == 0x63 and (rs1 or rs2)) or (op == 0x67 and rs1)
        if op == 0x03:                                     # load
            size = 1 << (f3 & 3)
            address = rs1
            data = rs1 or (mem and any(mem[0] + i in self.mem for i in range(size)))
        elif op == 0x23:                                   # store
            address, data = rs1, rs2
            for i in range(mem[2] if mem else 0):
                (self.mem.add if data else self.mem.discard)(mem[0] + i)
        elif op in (0x13, 0x67):
            data = rs1 and op == 0x13                      # jalr writes PC + 4
        elif op == 0x33:
            data = rs1 or rs2
        elif op == 0x73 and f3:                            # CSR instruction
            csr = insn >> 20
            data = csr in self.csrs
            source = rs1 if f3 < 4 else False
            writes = f3 & 3 == 1 or insn >> 15 & 31 != 0
            if writes and csr not in ALWAYS_OPEN:
                new = source or (f3 & 3 != 1 and data)
                (self.csrs.add if new else self.csrs.discard)(csr)
        if rd and op not in (0x23, 0x63):
            (self.regs.add if data else self.regs.discard)(rd)
        return address, data


def show(record):
    if record is None:
        return "nothing: the log ends here"
    if record[0] == "trap":
        return "pc %08x  trap %s, tval %08x" % (record[1], record[2], record[3])
    _, pc, insn, reg, mem, _ = record
    out = "pc %08x  insn %08x" % (pc, insn)
    if reg:
        out += "  x%d = %08x" % reg
    if mem:
        out += "  mem %08x" % mem[0]
        if mem[1] is not None:
            out += " <- %0*x" % (2 * mem[2], mem[1])
    return out


def difference(core, spike, values):
    """What differs between two records, or None. Counts what may differ in values[0]."""
    if spike is None:
        return "Spike stopped earlier"
    if core[1] != spike[1] and values[1].path:
        return SPLIT
    if core[0] != spike[0]:
        if (core[0] == "trap" and core[1] == spike[1] and core[2] == "illegal_instruction"
                and spike[2] & 0x7F == 0x73 and spike[2] >> 20 == MCOUNTINHIBIT):
            return ABSENT
        return "one traps, the other does not"
    if core[1] != spike[1]:
        return "different PC"
    if core[0] == "trap":
        values[1].csrs.discard(MTVAL)
        if core[2] != spike[2]:
            return "different trap cause"
        if core[3] != spike[3]:
            if core[2] != "breakpoint" or core[3] != 0 or spike[3] != spike[1]:
                return "different tval"
            values[1].csrs.add(MTVAL)
            values[0] += 1
        return None
    if core[2] != spike[2]:
        return "different instruction at the same PC"
    address, data = values[1].step(core[2], core[4])
    if (core[3] is None) != (spike[3] is None) or (core[3] and core[3][0] != spike[3][0]):
        return "different destination register"
    if (core[4] is None) != (spike[4] is None):
        return "only one accesses memory"
    skipped = False
    if core[3] and core[3][1] != spike[3][1]:
        if not data:
            return "different register value"
        skipped = True
    if core[4] and core[4][0] != spike[4][0]:
        if not address:
            return "different memory address"
        skipped = True
    if core[4] and core[4][1:] != spike[4][1:]:
        if not data or core[4][2] != spike[4][2]:
            return "different stored value"
        skipped = True
    values[0] += skipped
    return None


def main():
    name, core_file, spike_file = sys.argv[1:4]
    spike_records = records(spike_file)
    values = [0, OpenValues()]
    before = deque(maxlen=SHOW)
    done = traps = 0
    end = ""
    for core in records(core_file):
        spike = next(spike_records, None)
        problem = difference(core, spike, values)
        if problem in (SPLIT, ABSENT):
            end = "; stopped at " + problem
            break
        if problem:
            print("TRACE   : %s: DIFFERENT after %d instructions: %s" % (name, done, problem))
            for text in before:
                print("            " + text)
            print("    core    " + show(core))
            print("    Spike   " + show(spike) + ("    " + spike[-1] if spike else ""))
            return 1
        before.append(show(core) + "    " + spike[-1])
        done += 1
        traps += core[0] == "trap"
    if done == 0:
        print("TRACE   : %s: the core's trace is empty" % name)
        return 1
    note = ", %d open values not compared" % values[0] if values[0] else ""
    print("TRACE   : %s: same as Spike (%d instructions, %d traps%s%s)" % (name, done, traps, note, end))
    return 0


if __name__ == "__main__":
    sys.exit(main())
