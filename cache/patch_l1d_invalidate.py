#!/usr/bin/env python3
"""Give the generated L1D a "drop this line" input (coherent accelerator DMA).

OpenCache writes cache/output/l1d/l1d.v. Run this script after every regeneration:

    python3 cache/patch_l1d_invalidate.py [l1d.v [out.v]]

It changes nothing in the cache controller. It only
  * adds two inputs to module l1d: inv_csb (active low) and inv_addr (a line address, as on main_addr),
  * passes them on to the tag array instance as its drop port: row = low bits, tag = high bits.

At a rising edge with inv_csb = 0, the tag array (rtl/mem/l1d_tag_array.v) clears the valid bit of
that row if it holds that tag. The SoC sends the line address of every DMA write that the L2 accepts
(docs/accelerator_coherent_dma_proposal.md).

The widths come from the generated code itself (the tag array's write address and data), and are
checked against main_addr. If the code does not look as expected the script stops with a message
and writes nothing. Running it on a file that is already patched changes nothing.
"""
import re
import sys
from pathlib import Path

MARK = "// Patched by cache/patch_l1d_invalidate.py"


def fail(msg):
    sys.exit(f"patch_l1d_invalidate: {msg}; nothing written")


def one(pattern, text, what, flags=0):
    found = list(re.finditer(pattern, text, flags))
    if len(found) != 1:
        fail(f"expected exactly one {what}, found {len(found)}")
    return found[0]


def patch(text):
    # widths: row address of the tag array, tag (its data minus the valid bit), line address
    row_w = int(one(r"^\s*reg \[(\d+):0\] tag_write_addr0;$", text, "tag_write_addr0 declaration", re.M).group(1)) + 1
    tag_w = int(one(r"^\s*reg \[(\d+):0\] tag_write_din0;$", text, "tag_write_din0 declaration", re.M).group(1))
    line_w = int(one(r"^\s*output \[(\d+):0\] main_addr;$", text, "main_addr declaration", re.M).group(1)) + 1
    if row_w + tag_w != line_w:
        fail(f"row ({row_w}) + tag ({tag_w}) bits do not make the {line_w}-bit line address")

    # 1. the port list
    head = one(r"^module l1d\((.*)\);$", text, "module l1d header", re.M)
    text = text[:head.start()] + f"module l1d({head.group(1)}, inv_csb, inv_addr);" + text[head.end():]

    # 2. the declarations, next to rst
    rst = one(r"^  input rst;\n", text, "'input rst;' declaration", re.M)
    decl = (f"  {MARK}: drop port (coherent accelerator DMA)\n"
            f"  input inv_csb;\n"
            f"  input [{line_w - 1}:0] inv_addr;\n")
    text = text[:rst.end()] + decl + text[rst.end():]

    # 3. the tag array instance
    inst = one(r"(  l1d_tag_array \S+\s*\(\n)(.*?)(\n  \);)", text, "l1d_tag_array instance", re.S)
    body = inst.group(2).rstrip()
    if not body.endswith(")"):
        fail("the tag array instance does not end as expected")
    body += (",\n"
             f"    .inv_csb(inv_csb),\n"
             f"    .inv_addr(inv_addr[{row_w - 1}:0]),\n"
             f"    .inv_tag(inv_addr[{line_w - 1}:{row_w}])")
    text = text[:inst.start()] + inst.group(1) + body + inst.group(3) + text[inst.end():]

    # 4. a note at the top, under the generator's own line
    first_nl = text.index("\n") + 1
    note = (f"{MARK}: inputs inv_csb / inv_addr drop one line (its tag array's drop port).\n"
            f"// Rerun that script after regenerating this file with OpenCache.\n")
    return text[:first_nl] + note + text[first_nl:]


def main():
    here = Path(__file__).resolve().parent
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else here / "output" / "l1d" / "l1d.v"
    dst = Path(sys.argv[2]) if len(sys.argv) > 2 else src
    text = src.read_text()
    if MARK in text:
        print(f"patch_l1d_invalidate: {src} is already patched")
        if dst != src:
            dst.write_text(text)
        return
    dst.write_text(patch(text))
    print(f"patch_l1d_invalidate: wrote {dst}")


if __name__ == "__main__":
    main()
