#!/usr/bin/env python3
"""Compare the core's trace with Spike's log, instruction by instruction.

    compare_trace.py <name> <core trace> <spike log>

The core trace comes from tb_soc.v (+trace=<file>), the Spike log from
"spike -l --log-commits". Every finished instruction must have the same PC,
instruction bits, register write and memory access, and every trap the same
cause, PC and tval. The first difference ends the comparison, with the
instructions that led to it. Exit code: 0 if the two agree.

Spike starts in its boot ROM: 5 instructions at 0x1000 that jump to the program (it runs
with a device tree, for its MMU). The core starts at the program, so the script skips them.
The registers they leave non-zero (t0, a1) are open until the program writes them, and
Spike's instret is 5 ahead (as after an interrupt handler, below).

Some values may differ without an error, because the specification leaves them open
or because only real devices know them:
  - the cycle counter: Spike has no pipeline, so its cycles are not ours
  - mtval or stval after an ebreak: the core writes 0, Spike writes the PC
  - mvendorid, marchid and mimpid: they name the maker of the core
  - loads from devices and from the boot ROM, which the core's trace marks with "io" (it
    knows the physical address; Spike has plain memory there, or a ROM of its own), and mip
The script follows such a value through registers, memory and CSRs and does not
compare it or anything computed from it, and it counts what it left out. If a
branch on such a value sends the two different ways, there is nothing left to
compare: the comparison stops there without an error, and says so. It also stops
  - where a program uses mcountinhibit, an optional register that only Spike has
  - at an sc.w that works on the core and fails on Spike: Spike also drops its reservation
    at a wfi and every 5000 instructions, and the specification allows that. The script
    keeps its own record of the reservation: an sc.w that works without one is an error
  - at an sc.w that fails on the core because an interrupt (which Spike did not take)
    dropped the reservation after the lr.w

Interrupts: Spike runs without our devices, so it never takes a timer or device
interrupt. When the core takes one, the script checks that it was taken on the
instruction Spike runs next, skips the handler up to its mret, and expects the core to
go on exactly there, with nothing changed: the handlers of our programs leave no trace.
Afterwards the core's instret is Spike's plus the handler instructions skipped, and
mstatus, mepc, mcause and mtval are open until the next exception sets them again.
An interrupt that software raises itself (a supervisor one, set in mip by machine mode)
comes at the same instruction on both: when Spike's log has it too, it is compared like
an exception (same PC, same cause) and its handler is compared as well.
"""
import re
import sys
from collections import deque

CYCLE_CSRS = {0xB00, 0xB80, 0xC00, 0xC80, 0xC01, 0xC81}    # also time: Spike has no CLINT here
ID_CSRS = {0xF11, 0xF12, 0xF13}
MIP = 0x344
ALWAYS_OPEN = CYCLE_CSRS | ID_CSRS | {MIP}
INSTRET_LOW, INSTRET_HIGH = {0xC02, 0xB02}, {0xC82, 0xB82}
AFTER_INTERRUPT = {0x300, 0x341, 0x342, 0x343}     # mstatus (MPIE), mepc, mcause, mtval
MRET = 0x30200073
MCOUNTINHIBIT = 0x320
MTVAL, STVAL = 0x343, 0x143
SPIKE_ROM = range(0x1000, 0x1020)           # Spike's reset vector
SHOW = 8                                   # instructions shown before a difference
SPLIT = "a branch on an open value"        # reasons to stop without an error
ABSENT = "mcountinhibit, which the core does not have"
SC_FAILED = "an sc.w that Spike made fail"
SC_INTERRUPTED = "an sc.w that failed because an interrupt came after its lr.w"

COMMIT = re.compile(r"core +\d+: (\d) 0x([0-9a-f]+) \(0x([0-9a-f]+)\)(.*)")
TRAP = re.compile(r"core +\d+: exception trap_(\w+), epc 0x([0-9a-f]+)")
INTERRUPT = re.compile(r"core +\d+: interrupt (\w+), epc 0x([0-9a-f]+)")             # core
SPIKE_INTERRUPT = re.compile(r"core +\d+: exception interrupt #(\d+), epc 0x([0-9a-f]+)")
INTERRUPT_NAMES = {1: "supervisor_software", 3: "machine_software", 5: "supervisor_timer",
                   7: "machine_timer", 9: "supervisor_external", 11: "machine_external"}
TVAL = re.compile(r"core +\d+: +tval 0x([0-9a-f]+)")
DISASM = re.compile(r"core +\d+: 0x([0-9a-f]+) \(0x[0-9a-f]+\) (.*)")
REG = re.compile(r" x(\d+) +0x([0-9a-f]+)")
MEM = re.compile(r" mem 0x([0-9a-f]+)(?: 0x([0-9a-f]+))?")


def records(path):
    """Yield ('commit', pc, insn, (rd, value) or None, address read or None,
    (address, data, bytes) written or None, it went to a device (core only), text), ('trap', pc, cause name, tval, text) and
    ('interrupt', pc, cause name, 0, text). An amo*.w reads and writes. Interrupt causes
    get the names of INTERRUPT_NAMES in both logs."""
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
                read = write = None
                for address, data in MEM.findall(m[4]):
                    if data:
                        write = (int(address, 16), int(data, 16), len(data) // 2)
                    else:
                        read = int(address, 16)
                yield ("commit", int(m[2], 16), int(m[3], 16),
                       (int(reg[1]), int(reg[2], 16)) if reg else None, read, write,
                       m[4].endswith(" io"), text)
                continue
            m = TRAP.match(line)
            if m:
                trap = (int(m[2], 16), m[1])
                continue
            m = INTERRUPT.match(line) or SPIKE_INTERRUPT.match(line)
            if m:
                cause = m[1][6:] if m[1].startswith("cause_") else m[1]
                cause = INTERRUPT_NAMES.get(int(cause), m[1]) if cause.isdigit() else cause
                yield ("interrupt", int(m[2], 16), cause, 0, text)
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
        self.reservation = None            # address of the last lr.w, if an sc.w may still use it
        self.offset = 0                    # handler instructions the core ran and Spike did not
        self.lost = False                  # an interrupt dropped the reservation since the lr.w

    def store(self, write, is_open):
        for i in range(write[2] if write else 0):
            (self.mem.add if is_open else self.mem.discard)(write[0] + i)

    def step(self, insn, read, write, io=False):
        """Update for one instruction. Returns (address open, result open, store data open).
        io: the access went to a device or the boot ROM (the core's trace says so)."""
        op, rd, f3 = insn & 0x7F, insn >> 7 & 31, insn >> 12 & 7
        rs1, rs2 = insn >> 15 & 31 in self.regs, insn >> 20 & 31 in self.regs
        address = data = stored = False
        self.path = (op == 0x63 and (rs1 or rs2)) or (op == 0x67 and rs1)
        if op == 0x03:                                     # load
            size = 1 << (f3 & 3)
            address = rs1
            data = rs1 or (read is not None and (io or any(read + i in self.mem for i in range(size))))
        elif op == 0x23:                                   # store
            address, stored = rs1, rs2
            self.store(write, stored)
        elif op == 0x2F:                                   # lr.w, sc.w, amo*.w
            address = rs1
            data = read is not None and (rs1 or any(read + i in self.mem for i in range(4)))
            stored = rs2 or (data and insn >> 27 != 1)     # amoswap ignores the old value
            self.store(write, stored)
        elif op in (0x13, 0x67):
            data = rs1 and op == 0x13                      # jalr writes PC + 4
        elif op == 0x33:
            data = rs1 or rs2
        elif op == 0x73 and f3:                            # CSR instruction
            csr = insn >> 20
            data = csr in self.csrs or (self.offset and csr in INSTRET_LOW | INSTRET_HIGH)
            source = rs1 if f3 < 4 else False
            writes = f3 & 3 == 1 or insn >> 15 & 31 != 0
            if writes and csr not in ALWAYS_OPEN:
                new = source or (f3 & 3 != 1 and data)
                same = INSTRET_LOW if csr in INSTRET_LOW else INSTRET_HIGH if csr in INSTRET_HIGH else {csr}
                for c in same:                             # instret and minstret are one counter
                    (self.csrs.add if new else self.csrs.discard)(c)
                if csr in INSTRET_LOW:
                    self.offset = 0                        # from now on both count from the same value
        if rd and op not in (0x23, 0x63):
            (self.regs.add if data else self.regs.discard)(rd)
        return address, data, stored


def show(record):
    if record is None:
        return "nothing: the log ends here"
    if record[0] == "trap":
        return "pc %08x  trap %s, tval %08x" % (record[1], record[2], record[3])
    if record[0] == "interrupt":
        return "pc %08x  interrupt %s" % (record[1], record[2])
    _, pc, insn, reg, read, write, _, _ = record
    out = "pc %08x  insn %08x" % (pc, insn)
    if reg:
        out += "  x%d = %08x" % reg
    if read is not None:
        out += "  mem %08x" % read
    if write:
        out += "  mem %08x <- %0*x" % (write[0], 2 * write[2], write[1])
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
    if core[0] in ("trap", "interrupt"):
        values[1].reservation = None
        values[1].csrs -= AFTER_INTERRUPT | {STVAL}    # an exception sets them the same way in both
        if core[2] != spike[2]:
            return "different trap cause"
        if core[3] != spike[3]:
            if core[2] != "breakpoint" or core[3] != 0 or spike[3] != spike[1]:
                return "different tval"
            values[1].csrs |= {MTVAL, STVAL}           # whichever mode takes it
            values[0] += 1
        return None
    if core[2] != spike[2]:
        return "different instruction at the same PC"
    if core[2] & 0x7F == 0x2F and core[2] >> 27 == 2:      # lr.w
        values[1].reservation, values[1].lost = core[4], False
    if core[2] & 0x7F == 0x2F and core[2] >> 27 == 3:      # sc.w
        reserved, values[1].reservation = values[1].reservation, None
        if core[5] and core[5][0] != reserved:
            return "sc.w stored without a reservation"
        if core[5] and not spike[5]:
            return SC_FAILED
        if spike[5] and not core[5] and values[1].lost:
            return SC_INTERRUPTED
    offset = values[1].offset
    counter_open = core[2] >> 20 in values[1].csrs      # instret itself open (an open value written)
    address, data, stored = values[1].step(core[2], core[4], core[5], core[6])
    if (offset and not counter_open and core[2] & 0x7F == 0x73 and core[2] >> 12 & 7 and core[2] >> 20 in INSTRET_LOW
            and core[3] and spike[3] and core[3][1] != (spike[3][1] + offset) & 0xFFFFFFFF):
        return "instret is not Spike's %+d (handlers skipped, minus Spike's boot ROM)" % offset
    if (core[3] is None) != (spike[3] is None) or (core[3] and core[3][0] != spike[3][0]):
        return "different destination register"
    if (core[4] is None) != (spike[4] is None) or (core[5] is None) != (spike[5] is None):
        return "different kind of memory access"
    skipped = False
    if core[3] and core[3][1] != spike[3][1]:
        if not data:
            return "different register value"
        skipped = True
    if core[4] != spike[4] or (core[5] and core[5][0] != spike[5][0]):
        if not address:
            return "different memory address"
        skipped = True
    if core[5] and core[5][1:] != spike[5][1:]:
        if not stored or core[5][2] != spike[5][2]:
            return "different stored value"
        skipped = True
    values[0] += skipped
    return None


def skip_handler(core_records, epc):
    """Skip an interrupt handler: up to the first record at epc after an mret.
    Returns (that record or None, instructions skipped, problem or None)."""
    count, after_mret = 0, False
    for record in core_records:
        if after_mret and record[1] == epc:
            return record, count, None
        if record[0] != "commit":
            return record, count, "a %s inside the interrupt handler" % record[0]
        count += 1
        after_mret = record[2] == MRET
    return None, count, None


def main():
    name, core_file, spike_file = sys.argv[1:4]
    spike_records = records(spike_file)
    core_records = records(core_file)
    values = [0, OpenValues()]
    before = deque(maxlen=SHOW)
    done = traps = interrupts = 0
    end = ""
    spike = next(spike_records, None)
    while spike is not None and spike[0] == "commit" and spike[1] in SPIKE_ROM:
        if spike[3] and spike[3][1]:
            values[1].regs.add(spike[3][0])        # the core's registers start at 0
        values[1].offset -= 1                      # instret: Spike counts these
        spike = next(spike_records, None)
    for core in core_records:
        problem = None
        while core is not None and core[0] == "interrupt" and not problem and (spike is None or spike[0] != "interrupt"):
            if spike is not None and spike[1] != core[1] and values[1].path:
                problem = SPLIT
                break
            if spike is None or spike[1] != core[1]:
                problem = "interrupt taken at %08x, but Spike goes on at %s" % (
                    core[1], "%08x" % spike[1] if spike else "nothing")
                break
            epc, cause = core[1], core[2]
            core, skipped, problem = skip_handler(core_records, epc)
            before.append("interrupt %s at %08x: its handler of %d instructions skipped" % (cause, epc, skipped))
            values[1].offset += skipped
            values[1].csrs |= AFTER_INTERRUPT
            values[1].lost = values[1].lost or values[1].reservation is not None
            values[1].reservation = None
            interrupts += 1
        if core is None:
            break
        problem = problem or difference(core, spike, values)
        if problem in (SPLIT, ABSENT, SC_FAILED, SC_INTERRUPTED):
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
        traps += core[0] in ("trap", "interrupt")
        spike = next(spike_records, None)
    if done == 0:
        print("TRACE   : %s: the core's trace is empty" % name)
        return 1
    note = ", %d interrupts (handlers skipped)" % interrupts if interrupts else ""
    note += ", %d open values not compared" % values[0] if values[0] else ""
    print("TRACE   : %s: same as Spike (%d instructions, %d traps%s%s)" % (name, done, traps, note, end))
    return 0


if __name__ == "__main__":
    sys.exit(main())
