#!/usr/bin/env python3
"""insert_scan.py -- full-scan insertion on a sky130hd gate netlist.

There is no open-source scan-insertion tool in this flow the way there is
a synthesiser (Yosys) and a place-and-route engine (OpenROAD): DFT
insertion is normally a synthesis-tool feature (DC's insert_dft, Genus's
scan_insert, or a dedicated tool like Tessent). sky130hd's cell library
does carry real scan flip-flops though (sky130_fd_sc_hd__sdfxtp/sdfrtp/
sdfstp, one-for-one with the plain dfxtp/dfrtp/dfstp this design's flops
already synthesise to -- confirmed against the liberty: same D/Q/CLK/
RESET_B/SET_B pins, plus SCD (scan data in) and SCE (scan enable)). So
this script does the one well-defined mechanical step a scan-insertion
tool performs -- replace every flop with its scan-cell twin and stitch
SCD(i) = Q(i-1) into a single shift register -- against a netlist Yosys
already produced. It works purely on the text write_verilog emits: no new
cell needs to be characterised, no functional D/Q/CLK/reset connection
changes, only two ports are added per flop.

What this deliberately does not attempt: placement-aware chain
reordering (real tools stitch by physical proximity during/after
placement; this uses netlist declaration order, which is exactly what
"logical" scan insertion produces before a placer gets to reorder it),
and multiple chains for chain-length balancing (one chain, every scan
flop in the design -- reasonable at this design's scale of ~1850 flops).

Also emits a standalone scan_chain_only.v: the same flop instances, cell
types and stitching as the real design, minus everything else. Shifting
in scan mode never touches D (SCE=1 selects SCD unconditionally), so chain
integrity is fully decoupled from the ~80 combinational cell types
elsewhere in the netlist. Isolating it this way means the shift-test
testbench only needs behavioural models for the 2 flop types actually
used (sdfrtp_1, sdfstp_2) instead of the whole cell library, and a failure
can only mean a stitching bug, not an unrelated combinational-model bug.

Usage:
    python3 dft/insert_scan.py dft/cascade_core_sky130.v dft/cascade_core_scan.v
"""

from __future__ import annotations

import re
import sys

FLOP_TYPES = {
    "dfxtp": "sdfxtp",   # no reset
    "dfrtp": "sdfrtp",   # async reset, active-low RESET_B
    "dfstp": "sdfstp",   # async set,   active-low SET_B
}

# Matches exactly what synth_sky130.ys's write_verilog emits (verified
# against the actual netlist, not assumed): cell type, instance name, then
# CLK/D/Q in that order, then optionally RESET_B or SET_B. Verilog's last
# port in an instantiation carries no trailing comma -- in this netlist
# that is always RESET_B/SET_B when present, but the comma is made
# optional on every port line rather than hardcoded onto Q specifically,
# so a future dfxtp instance (no reset pin at all, making Q the last
# port) would not silently stop matching.
FLOP_RE = re.compile(
    r"  sky130_fd_sc_hd__(dfxtp|dfrtp|dfstp)_(\d+) (\S+) \(\n"
    r"    \.CLK\(([^)]+)\),?\n"
    r"    \.D\(([^)]+)\),?\n"
    r"    \.Q\(([^)]+)\),?\n"
    r"(?:    \.(RESET_B|SET_B)\(([^)]+)\),?\n)?"
    r"  \);\n"
)

MODULE_RE = re.compile(r"^module (\w+)\(([^)]*)\);\n", re.MULTILINE)


def write_chain_only(path, chain):
    """The same instances/types/stitching as the real netlist, D tied off
    (irrelevant in scan mode) so nothing needs the surrounding combinational
    cloud to elaborate."""
    lines = ["module scan_chain_only(clk, rst_n, scan_en, scan_in, scan_out);",
             "  input clk, rst_n, scan_en, scan_in;",
             "  output scan_out;",
             "  wire d_tie = 1'b0;", ""]
    for i, (inst, scan_type, reset_kind, q_net) in enumerate(chain):
        prev = "scan_in" if i == 0 else f"q{i-1}"
        lines.append(f"  wire q{i};")
        cell = [f"  sky130_fd_sc_hd__{scan_type} {inst} (",
                "    .CLK(clk),",
                "    .D(d_tie),",
                f"    .Q(q{i}),"]
        if reset_kind:
            cell.append(f"    .{reset_kind}(rst_n),")
        cell.append(f"    .SCD({prev}),")
        cell.append("    .SCE(scan_en)")
        cell.append("  );")
        lines.append("\n".join(cell))
    lines.append(f"  assign scan_out = q{len(chain)-1};")
    lines.append("endmodule")
    open(path, "w").write("\n".join(lines) + "\n")


def main() -> int:
    if len(sys.argv) != 4:
        sys.exit("usage: insert_scan.py <in.v> <out.v> <chain_only_out.v>")
    src_path, dst_path, chain_path = sys.argv[1], sys.argv[2], sys.argv[3]

    text = open(src_path).read()

    matches = list(FLOP_RE.finditer(text))
    if not matches:
        sys.exit("no sky130_fd_sc_hd__d{fxtp,rtp,stp} instances found -- "
                  "did synth_sky130.ys's format change?")

    chain = []  # (instance_name, scan_cell_type, reset_kind, q_net)
    pieces = []
    cursor = 0
    for i, m in enumerate(matches):
        base, strength, inst, clk, d, q, reset_kind, reset_net = m.groups()
        scan_type = f"{FLOP_TYPES[base]}_{strength}"

        prev_q = "scan_in" if i == 0 else chain[-1][3]

        lines = [f"  sky130_fd_sc_hd__{scan_type} {inst} (",
                 f"    .CLK({clk}),",
                 f"    .D({d}),",
                 f"    .Q({q}),"]
        if reset_kind:
            lines.append(f"    .{reset_kind}({reset_net}),")
        lines.append(f"    .SCD({prev_q}),")
        lines.append(f"    .SCE(scan_en)")
        lines.append("  );\n")

        pieces.append(text[cursor:m.start()])
        pieces.append("\n".join(lines))
        cursor = m.end()
        chain.append((inst, scan_type, reset_kind, q))

    pieces.append(text[cursor:])
    out = "".join(pieces)

    # New top-level ports, and the scan-out tap off the last flop in chain
    # order. Declarations are inserted right after the module header --
    # Verilog does not require input/output declarations to sit next to
    # their alphabetical neighbours, only to precede first use, so this
    # avoids re-deriving Yosys's sorted declaration block.
    mod = MODULE_RE.search(out)
    if not mod:
        sys.exit("could not find the module header to add scan ports to")
    new_header = (f"module {mod.group(1)}({mod.group(2)}, scan_en, scan_in, "
                  f"scan_out);\n"
                  f"  input scan_en;\n"
                  f"  input scan_in;\n"
                  f"  output scan_out;\n")
    out = out[:mod.start()] + new_header + out[mod.end():]

    last_q = chain[-1][3]
    out = out.replace("endmodule", f"  assign scan_out = {last_q};\nendmodule", 1)

    open(dst_path, "w").write(out)
    write_chain_only(chain_path, chain)

    print(f"scan chain: {len(chain)} flops")
    print(f"  first (scan_in side)  : {chain[0][0]}")
    print(f"  last  (scan_out side) : {chain[-1][0]}")
    print(f"wrote {dst_path}")
    print(f"wrote {chain_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
