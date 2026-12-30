#!/usr/bin/env python3
"""The SoC's device tree (SOC-5), written as soc.dts (to read) and soc.dtb (the flattened
device tree that the boot ROM hands to the software in a1).

    python3 devicetree.py <output directory> [--clock HZ]

The tree follows the requirements document (appendix C) and rtl/soc/addr_map.v. It is built
here because dtc is not installed: the flattened format is simple (a header, a structure
block of nodes and properties, and a block of property names), and writing the .dts from
the same description keeps the two the same. Check it with dtc where dtc exists:
    dtc -I dtb -O dts soc.dtb

mtime counts clock cycles, so timebase-frequency is the clock frequency; the UART's
clock-frequency too. The core has the Sv32 MMU since milestone 5 (mmu-type "riscv,sv32"); the kernel
without virtual memory of milestone 4 does not use it. zicntr: cycle, time and instret. The
accelerator is marked dma-coherent: its DMA keeps the L1D up to date in hardware (MEM-2).
"""
import struct
import sys

CLOCK = 10_000_000                     # Hz (placeholder; the simulation has no real time)
CPU_INTC, PLIC = 1, 2                  # phandles


def tree(clock):
    def cell(*v):
        return ("cells", list(v))
    return ("", [
        ("#address-cells", cell(1)), ("#size-cells", cell(1)),
        ("compatible", ("strings", ["rv32soc,board"])),
        ("model", ("strings", ["RV32IMA SoC with matmul_accel"])),
        ("chosen", [
            ("bootargs", ("strings", ["console=ttyS0 earlycon=uart8250,mmio32,0x10000000"])),
            ("stdout-path", ("strings", ["/soc/serial@10000000:115200n8"])),
        ]),
        ("cpus", [
            ("#address-cells", cell(1)), ("#size-cells", cell(0)),
            ("timebase-frequency", cell(clock)),
            ("cpu@0", [
                ("device_type", ("strings", ["cpu"])), ("reg", cell(0)),
                ("status", ("strings", ["okay"])),
                ("compatible", ("strings", ["riscv"])),
                ("riscv,isa", ("strings", ["rv32ima_zicntr_zicsr_zifencei"])),
                ("riscv,isa-base", ("strings", ["rv32i"])),
                ("riscv,isa-extensions", ("strings", ["i", "m", "a", "zicntr", "zicsr", "zifencei"])),
                ("mmu-type", ("strings", ["riscv,sv32"])),
                ("interrupt-controller", [
                    ("#address-cells", cell(0)), ("#interrupt-cells", cell(1)),
                    ("interrupt-controller", ("empty", None)),
                    ("compatible", ("strings", ["riscv,cpu-intc"])),
                    ("phandle", cell(CPU_INTC)),
                ]),
            ]),
        ]),
        ("memory@80000000", [
            ("device_type", ("strings", ["memory"])),
            ("reg", cell(0x80000000, 0x04000000)),                 # 64 MB
        ]),
        ("soc", [
            ("#address-cells", cell(1)), ("#size-cells", cell(1)),
            ("compatible", ("strings", ["simple-bus"])),
            ("ranges", ("empty", None)),
            ("timer@2000000", [
                ("compatible", ("strings", ["sifive,clint0", "riscv,clint0"])),
                ("reg", cell(0x02000000, 0x10000)),
                ("interrupts-extended", cell(CPU_INTC, 3, CPU_INTC, 7)),   # software, timer
            ]),
            ("interrupt-controller@c000000", [
                ("compatible", ("strings", ["sifive,plic-1.0.0", "riscv,plic0"])),
                ("reg", cell(0x0c000000, 0x04000000)),
                ("#address-cells", cell(0)), ("#interrupt-cells", cell(1)),
                ("interrupt-controller", ("empty", None)),
                ("interrupts-extended", cell(CPU_INTC, 11, CPU_INTC, 9)),  # contexts: machine, supervisor
                ("riscv,ndev", cell(2)),
                ("phandle", cell(PLIC)),
            ]),
            ("serial@10000000", [
                ("compatible", ("strings", ["ns16550a"])),
                ("reg", cell(0x10000000, 0x100)),
                ("reg-shift", cell(2)), ("reg-io-width", cell(4)),
                ("clock-frequency", cell(clock)),
                ("current-speed", cell(115200)),
                ("interrupt-parent", cell(PLIC)), ("interrupts", cell(1)),
            ]),
            ("accelerator@40000000", [
                ("compatible", ("strings", ["rv32soc,matmul-accel"])),
                ("reg", cell(0x40000000, 0x2000)),
                ("interrupt-parent", cell(PLIC)), ("interrupts", cell(2)),
                # its DMA is coherent with the L1D in hardware (docs/accelerator_coherent_dma_proposal.md)
                ("dma-coherent", ("empty", None)),
            ]),
        ]),
    ])


def value_bytes(kind, v):
    if kind == "cells":
        return b"".join(struct.pack(">I", x) for x in v)
    if kind == "strings":
        return b"".join(s.encode() + b"\0" for s in v)
    return b""


def dtb(root):
    strings, offsets, struct_block = b"", {}, b""

    def name_off(n):
        nonlocal strings
        if n not in offsets:
            offsets[n] = len(strings)
            strings += n.encode() + b"\0"
        return offsets[n]

    def pad(b):
        return b + b"\0" * (-len(b) % 4)

    def node(name, items):
        nonlocal struct_block
        struct_block += struct.pack(">I", 1) + pad(name.encode() + b"\0")        # BEGIN_NODE
        for n, v in items:                                                     # properties first
            if isinstance(v, tuple):
                data = value_bytes(*v)
                struct_block += struct.pack(">III", 3, len(data), name_off(n)) + pad(data)
        for n, v in items:
            if isinstance(v, list):
                node(n, v)
        struct_block += struct.pack(">I", 2)                                   # END_NODE

    node(*root)
    struct_block += struct.pack(">I", 9)                                       # END
    header_size, rsvmap = 40, struct.pack(">QQ", 0, 0)
    off_rsv = header_size
    off_struct = off_rsv + len(rsvmap)
    off_strings = off_struct + len(struct_block)
    total = off_strings + len(strings)
    header = struct.pack(">10I", 0xd00dfeed, total, off_struct, off_strings, off_rsv, 17, 16, 0,
                         len(strings), len(struct_block))
    return header + rsvmap + struct_block + strings


def dts(root):
    out = ["/dts-v1/;", ""]

    def fmt(kind, v):
        if kind == "cells":
            return "<" + " ".join("0x%x" % x if x > 9 else str(x) for x in v) + ">"
        if kind == "strings":
            return ", ".join('"%s"' % s for s in v)
        return None

    def node(name, items, depth):
        ind = "\t" * depth
        out.append("%s%s {" % (ind, name or "/"))
        for n, v in items:
            if isinstance(v, tuple):
                f = fmt(*v)
                out.append("%s\t%s;" % (ind, n) if f is None else "%s\t%s = %s;" % (ind, n, f))
        for n, v in items:
            if isinstance(v, list):
                out.append("")
                node(n, v, depth + 1)
        out.append("%s};" % ind)

    node(*root, 0)
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    outdir = sys.argv[1] if len(sys.argv) > 1 else "."
    clock = int(sys.argv[sys.argv.index("--clock") + 1]) if "--clock" in sys.argv else CLOCK
    root = tree(clock)
    blob = dtb(root)
    open(outdir + "/soc.dtb", "wb").write(blob)
    open(outdir + "/soc.dts", "w").write(
        "// Generated by sw/boot/devicetree.py: the SoC's device tree (rtl/soc/addr_map.v)\n" + dts(root))
    print("soc.dtb: %d bytes" % len(blob))
