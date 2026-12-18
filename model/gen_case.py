#!/usr/bin/env python3
"""Generate MMIO integration test vectors for tb_tile_mmio.

A leaner sibling of systolic-tile/model/gen_vectors.py: this repo only
needs a couple of matmul cases to prove tile_mmio's register interface
wires up to the tile correctly, not the full geometry/FPGA-ROM sweep the
tile's own repo covers -- that RTL is unmodified here and already proven
there. Reusing golden.py (copied verbatim from systolic-tile) keeps this
repo checked against the exact same arithmetic definition.

Usage:
    python3 model/gen_case.py            # write tb/vectors/<case>/*.hex
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import golden  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "tb" / "vectors"

ROWS = COLS = 8

# name       M   K   relu  amp  quant
CASES = [
    ("basic",  4,  8, False,   8, (4096, 14)),  # scale exactly 1/4, hand-checkable
    ("multi", 16, 32, True,  128, None),         # 4 passes of K-tiling + relu, through MMIO
    ("mixed_sat", 12, 8, False, 128, (4096, 19)),  # clamped and unclamped beats in one queue
]


def write_lines(path: Path, lines) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n")


def build_and_emit(name, m, k, relu, amp, quant, seed):
    if k % ROWS:
        raise ValueError(f"case {name}: K={k} must be a multiple of ROWS={ROWS}")
    passes = k // ROWS

    rng = np.random.default_rng(seed)
    a = rng.integers(-amp, amp, size=(m, k), dtype=np.int64)
    w = rng.integers(-amp, amp, size=(k, COLS), dtype=np.int64)

    acc = golden.matmul_int32(a, w)
    golden.check_acc_range(acc)

    bias_amp = max(1, int(np.percentile(np.abs(acc), 50)) // 4)
    bias = rng.integers(-bias_amp, bias_amp + 1, size=COLS, dtype=np.int64)

    if isinstance(quant, tuple):
        mult, shift = quant
    else:
        mult, shift = golden.choose_quant(acc + bias[np.newaxis, :])

    y = golden.requantize_vec(acc, bias, mult, shift, relu)

    # A quantized byte at a rail need not have clamped: compute the flag
    # from the pre-clamp integer rather than from the final byte value.
    def clamped(value, adjustment):
        scaled = (int(value) + int(adjustment)) * int(mult)
        if shift > 0:
            scaled = (scaled + (1 << (shift - 1))) >> shift
        return not (0 if relu else golden.INT8_MIN) <= scaled <= golden.INT8_MAX

    clamp_flags = [any(clamped(value, adjustment) for value, adjustment
                       in zip(acc_row, bias)) for acc_row in acc]

    outdir = OUT / name
    write_lines(outdir / "meta.hex", [
        f"{m:04x}", f"{k:04x}", f"{COLS:04x}", f"{passes:04x}",
        f"{mult:04x}", f"{shift:04x}", f"{int(relu):04x}",
    ])
    write_lines(outdir / "a.hex", list(golden.activation_beats(a, ROWS, passes)))
    write_lines(outdir / "w.hex", list(golden.weight_beats(w, ROWS, COLS, passes)))
    write_lines(outdir / "bias.hex", [golden.pack_lanes(bias, 32)])
    write_lines(outdir / "y.hex", list(golden.result_beats(y)))
    write_lines(outdir / "sat.hex", [str(int(flag)) for flag in clamp_flags])

    print(f"  {name:8s} M={m:3d} K={k:3d} passes={passes} relu={int(relu)} "
          f"mult={mult:5d} shift={shift:2d}")


def main() -> int:
    print("generating tile_mmio integration vectors:")
    for seed, (name, m, k, relu, amp, quant) in enumerate(CASES):
        build_and_emit(name, m, k, relu, amp, quant, seed=seed)
    print("done")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
