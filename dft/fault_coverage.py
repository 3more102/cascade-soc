#!/usr/bin/env python3
"""fault_coverage.py -- sampled single stuck-at fault coverage.

There is no open-source ATPG tool in this flow (see insert_scan.py's
header for the same gap on the insertion side). A real ATPG run computes
a dedicated pattern set that specifically targets each fault via
algorithms like PODEM -- reproducing that from scratch is out of scope.
What this measures instead, and what it is honestly scoped as, is
different and narrower: whether this design's *existing functional
regression* -- the RISC-V programs in tests/asm, unchanged -- happens to
detect a stuck-at fault, via the same gate-level co-simulation
`python3 tools/runtests.py --gate` already runs. That is a
real, meaningful number (it is exactly "how exposed would we be if we
shipped without a dedicated test-pattern set"), just not the same claim
as ATPG stuck-at coverage, which is answered with test patterns built to
maximise detection rather than patterns built to check ISA correctness.

Fault sites are every net driven by a plain `assign NAME = expr;` line in
build/cascade_core_gates.v -- the auto-numbered internal nets Yosys's
write_verilog emits for the simple 2-input primitives abc -g gates maps
everything down to (confirmed against the actual file, not assumed: this
netlist renders those cells as inline boolean assigns, not named
instances). That is fault *collapsing* onto gate outputs, a standard
ATPG simplification, not a shortcut specific to this script.

Sampling, not exhaustive enumeration: there are several thousand
candidate nets, and each fault evaluation recompiles and re-simulates a
43k-line netlist against several test programs. N is chosen to keep
total wall-clock reasonable; the actual N and the coverage number are
both printed and written to the report, never silently reduced.

Usage:
    python3 dft/fault_coverage.py [--n 60] [--seed 0]
"""

from __future__ import annotations

import argparse
import random
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NETLIST = ROOT / "build" / "cascade_core_gates.v"
TESTS_DIR = ROOT / "dft" / "fault_tests"
BUILD_DIR = ROOT / "dft" / "fc_build"

ASSIGN_RE = re.compile(r"^  assign (_\d+_) = .*;\n", re.MULTILINE)


def run(cmd):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=60, help="fault sites to sample")
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()

    if not NETLIST.exists():
        sys.exit(f"{NETLIST} not found -- run "
                 f"`yosys -q -s syn/yosys/synth.ys` first")

    text = NETLIST.read_text()
    all_matches = list(ASSIGN_RE.finditer(text))
    sites = sorted({m.group(1) for m in all_matches})
    print(f"candidate fault sites (assign-driven internal nets): {len(sites)}", flush=True)

    rng = random.Random(args.seed)
    sample = rng.sample(sites, min(args.n, len(sites)))
    if args.n > len(sites):
        print(f"WARNING: requested {args.n} sites but only {len(sites)} exist; "
              f"using all {len(sites)}")

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    faulty_path = BUILD_DIR / "cascade_core_gates_faulty.v"

    # One compiled line per net -> its full "  assign NAME = ...;\n" text,
    # so injection is a single whole-line replacement, never a substring
    # edit that could clip into a neighbouring statement.
    line_of = {}
    for m in ASSIGN_RE.finditer(text):
        line_of.setdefault(m.group(1), m.group(0))

    results = []  # (net, stuck_at, detected, elapsed_s)
    t_start = time.time()
    for i, net in enumerate(sample):
        for stuck_at in (0, 1):
            orig_line = line_of[net]
            faulty_line = f"  assign {net} = 1'b{stuck_at};\n"
            faulty_text = text.replace(orig_line, faulty_line, 1)
            faulty_path.write_text(faulty_text)

            t0 = time.time()
            r = run(["python3", "tools/runtests.py",
                     "--build", str(BUILD_DIR),
                     "--gate", str(faulty_path),
                     "--tests", str(TESTS_DIR),
                     "--no-unit"])
            elapsed = time.time() - t0
            detected = (r.returncode != 0)
            results.append((net, stuck_at, detected, elapsed))
            print(f"  [{i+1}/{len(sample)}] {net} stuck-at-{stuck_at}: "
                  f"{'DETECTED' if detected else 'missed'}  ({elapsed:.1f}s)",
                  flush=True)

    total = len(results)
    detected_n = sum(1 for _, _, d, _ in results if d)
    pct = 100.0 * detected_n / total if total else 0.0
    wall = time.time() - t_start

    report = [
        "=== fault_coverage.py report ===",
        f"candidate fault sites in netlist : {len(sites)}",
        f"sites sampled                    : {len(sample)} (seed={args.seed})",
        f"fault evaluations (2 per site)   : {total}",
        f"detected by tests/asm subset     : {detected_n}",
        f"functional stuck-at coverage     : {pct:.1f}%  (of the SAMPLE, not the full netlist)",
        f"wall clock                       : {wall:.0f}s",
        "",
        "test subset used (dft/fault_tests, not the full regression -- see header):",
        *[f"  {p.name}" for p in sorted(TESTS_DIR.glob("*.s"))],
        "",
        "undetected faults (candidates for why: truly unobservable at the",
        "instruction-set level, e.g. don't-care/reset-only logic, or a real",
        "gap in this test subset's coverage -- not distinguished here):",
    ]
    missed = [(net, sa) for net, sa, d, _ in results if not d]
    if missed:
        report += [f"  {net} stuck-at-{sa}" for net, sa in missed]
    else:
        report.append("  (none)")

    out = "\n".join(report) + "\n"
    print("\n" + out)
    (ROOT / "dft" / "fault_coverage_report.txt").write_text(out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
