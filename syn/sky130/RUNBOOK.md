# Running cascade_soc through ORFS

From the ORFS `flow/` directory, with `DESIGN_HOME` pointed at this repo:

```bash
export DESIGN_HOME=/path/to/cascade-soc
export DESIGN_CONFIG=$DESIGN_HOME/syn/sky130/config.mk
make synth        # yosys, slang frontend -- read this first, it's the
                   # step most likely to need a config.mk fix (missing
                   # include dir, an unmapped construct, etc.)
make floorplan
make place
make cts
make route
make finish        # DRC/LVS signoff + final reports
```

Or `make` with no target to run the whole thing in one shot once `synth`
has been confirmed clean once.

## What to pull out afterward

| Report | Path (relative to `flow/`) | Goes into |
|---|---|---|
| Timing (WNS/TNS) | `reports/sky130hd/cascade_soc/base/*_route.rpt` (or the latest stage that ran) | README PPA table |
| Area | `reports/sky130hd/cascade_soc/base/*_final.rpt` | README PPA table |
| Power | `reports/sky130hd/cascade_soc/base/*_power.rpt` | README PPA table + the clock-gating A/B below |
| Final GDS | `results/sky130hd/cascade_soc/base/6_final.gds` | layout render (klayout) |
| DRC/LVS | `reports/sky130hd/cascade_soc/base/*_drc.rpt` / `*_lvs.rpt` | README signoff line |

Layout render: `klayout -zz -rd design_name=cascade_soc -r <ORFS klayout render script>`
or open `6_final.gds` directly in the KLayout GUI and export a PNG.

## Clock-gating A/B (quantifying tile_mmio's ICG, not just asserting it)

Two full runs, same everything else:

```bash
# A: as designed
make clean_all && make       # rtl/tile_mmio.v's real dlclkp_1 path

# B: gate bypassed (tile_gclk = clk), for comparison only -- see the
# CASCADE_SOC_DISABLE_ICG comment in rtl/tile_mmio.v
make clean_all
make VERILOG_DEFINES="-D CASCADE_SOC_DISABLE_ICG"   # confirmed real:
                                                      # synth_preamble.tcl
                                                      # reads VERILOG_DEFINES
                                                      # for both the slang
                                                      # and default HDL
                                                      # frontends and passes
                                                      # it straight through
                                                      # as a Verilog -D;
                                                      # designs/asap7/cva6
                                                      # is a real in-tree
                                                      # example of the same
                                                      # pattern. A command-
                                                      # line VERILOG_DEFINES
                                                      # overrides config.mk's
                                                      # (unset) value -- no
                                                      # edit to config.mk
                                                      # needed for this
                                                      # one-off comparison
                                                      # run.
```

Diff the two `*_power.rpt` files. Report the real percentage, not an
assumed one -- and if B turns out cheaper to just hand-edit
`rtl/tile_mmio.v`'s `` `ifdef`` directly and re-run `make synth` onward
for that one comparison run instead of using `VERILOG_DEFINES`, that is a
perfectly fine substitute; the number is what matters, not the mechanism
for getting there.

## Known unknowns going in

- `clk_period = 10.0` in `constraint.sdc` is a starting point (see that
  file's own header comment) -- expect to revisit after the first `make`
  reports real WNS/TNS.
- `CORE_UTILIZATION = 35` is a guess carried over from gcd/ibex's
  ballpark, not measured for this design's actual cell area
  (`dft/synth_stat.txt` has cascade_core alone at ~137,712 um^2 post
  synthesis; the full SoC including the accelerator will be larger --
  size the floorplan from that, not from this placeholder, once `make
  synth` reports real numbers).
- `SWAP_ARITH_OPERATORS` and the adder-mapping default are both unverified
  for this specific netlist -- gcd/ibex's choices don't necessarily
  transfer, re-check against this design's own synthesis report before
  assuming either is right.

## Known limitations (decided, not oversights -- explain these in the PPA writeup)

- `imem`/`dmem` are overridden to 512 words each via `VERILOG_TOP_PARAMS`
  in `config.mk` (default is 1024). They are plain flop arrays, not an
  SRAM macro -- this flow has no memory compiler wired in -- so every
  word is real flip-flops: 512*32*2 = 32768 of them, against ~1847 for
  the rest of cascade_core (`dft/synth_stat.txt`). Even at the reduced
  size, expect the PPA report's area/power to read as memory-dominated
  and not very representative of the core or the accelerator. Say this
  plainly when reporting numbers rather than presenting them as if they
  characterize the interesting logic -- a real chip would use a memory
  compiler / SRAM macro instead of this. 512 was sized with 2x margin
  over the largest existing test program's real footprint (262 words,
  `tests/asm/13_muldiv_hazard.s` -- see the measurement command and
  full rationale in `config.mk`'s own comment); if a future test needs
  more than ~500 words, raise `IMEM_WORDS`/`DMEM_WORDS` there rather
  than silently failing at the `tools/asm.py` overflow check.
