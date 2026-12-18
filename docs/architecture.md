# Architecture

`cascade-soc` is [cascade-rv32i](https://github.com/3more102/cascade-rv32i)'s
5-stage RV32IM(+Zicsr) core with [systolic-tile](https://github.com/3more102/systolic-tile)'s
8x8 INT8 systolic array wired on as a memory-mapped accelerator, being taken
through a real RTL-to-GDSII flow on sky130hd -- DFT is complete (below); the
synthesis-through-GDSII backend flow is configured and pre-flight-checked but
**not yet run to completion** (see [Backend flow](#backend-flow-sky130hd)).
Both source cores are used unmodified except for one hazard fix in
`cascade_core.v` (below); the new work is the bus adapter, the integration
verification, DFT, and the backend flow configuration.

---

## Block diagram

```mermaid
flowchart LR
    CORE["cascade_core<br/>5-stage RV32IM+Zicsr"] -->|imem_addr| IMEM[imem]
    IMEM -->|imem_rdata| CORE
    CORE <-->|dmem bus| DEC{"addr[31] is_io?<br/>addr[8] is_accel?"}
    DEC -->|RAM| DMEM[dmem]
    DEC -->|legacy I/O<br/>addr[8]=0| IO["UART tx / LED"]
    DEC -->|accelerator<br/>addr[8]=1| MMIO["tile_mmio<br/>register adapter"]
    MMIO <-->|CTRL/STATUS/CFG<br/>+ 2x32b push/pop| TILE["systolic_tile<br/>8x8 INT8, unmodified"]
```

One bus master (the core), one register-mapped peripheral added alongside the
UART and LED already there. `docs` deliberately does not add a bus fabric --
see [Why polled MMIO](#why-polled-mmio-not-axi-dma) below.

---

## Address map

| Range | Contents |
|---|---|
| `0x0000_0000 .. DMEM_WORDS*4-1` | data RAM |
| `0x8000_0000` | W: UART transmit |
| `0x8000_0004` | R: status, bit0 = transmitter busy |
| `0x8000_0008` | R/W: 8-bit LED register |
| `0x8000_0100 .. 0x8000_01FF` | systolic-tile accelerator (`tile_mmio`) |

`addr[31]` still means "this is I/O, not RAM" exactly as in cascade-rv32i.
Inside I/O space, `addr[8]` is new: 0 selects the original decode (untouched,
still just `addr[7:0]`), 1 selects the accelerator block. Both regions are
one AND-gate deep, so the MEM-stage combinational path is not lengthened.

---

## `tile_mmio` register map

Byte offsets from `0x8000_0100`:

| Offset | Name | R/W | Contents |
|---|---|---|---|
| `0x00` | CTRL | W | `[3]` relu `[2]` last_pass `[1]` first_pass `[0]` start |
| `0x04` | STATUS | R | `[0]` busy `[1]` done `[2]` w_rdy `[3]` a_rdy `[4]` y_valid `[5]` y_last `[6]` sat_hit |
| `0x08` | CFG_M_LEN | W | `[15:0]` |
| `0x0C` | CFG_MULT | W | `[15:0]` |
| `0x10` | CFG_SHIFT | W | `[5:0]` |
| `0x14..0x30` | CFG_BIAS0..7 | W | signed 32-bit, one word per output column |
| `0x34/0x38` | W_DATA_LO/HI | W | weight beat (64b, split at bit 32); HI write commits |
| `0x3C/0x40` | A_DATA_LO/HI | W | activation beat; HI write commits |
| `0x44/0x48` | Y_DATA_LO/HI | R | result beat; LO is a pure peek, HI read pops |

STATUS bit 6 is the saturation flag for the same FIFO head as Y_DATA and STATUS bit 5; it travels with the result even when software delays reading it.

Full bit-level rationale lives in [`rtl/tile_mmio.v`](../rtl/tile_mmio.v)'s
header comment, not duplicated here.

### Push/pop protocol

Software polls `w_rdy`/`a_rdy` before writing a beat and `y_valid` before
reading one -- the same pattern the UART's `tx_busy` already uses. Each push
port is a one-entry skid buffer (`W_DATA_HI` write posts a pending beat that
holds `w_valid` until the tile actually accepts it), not a one-cycle pulse:
a pulse-on-write design would silently drop a beat if the tile's own
`w_ready` happened to drop between the poll and the write. `tests/asm/14_accel_smoke.s`
exercises exactly this sequence with a real, fetched-and-executed RISC-V
program.

**Interleaving is not optional once `M > FIFO_DEPTH` (8).** Results release
only on the last pass, and pushing every activation beat of that pass before
popping any result overflows the output FIFO, which freezes the whole array
(`systolic_tile`'s array-wide `stall`/`en`) -- including `a_ready`, which the
host is waiting on to finish pushing. `tb/tb_tile_mmio.sv` hit this
deadlock directly (see [Verification](#verification) below) before its
stimulus was fixed to pop opportunistically during the push loop; any real
firmware driving this accelerator needs the same discipline.

### Why polled MMIO, not AXI-DMA

`cascade_soc` has exactly one bus master and no DMA engine anywhere in it.
Building an AXI-lite (or even a custom burst) interface for a single-master,
software-polled SoC would add a real amount of RTL and verification surface
to prove something the workload here never needs: overlapping the CPU with
accelerator I/O. That is a legitimate next step for a SoC with a second
master, and is called out as one in the ideas below, not implemented as
unused scaffolding now.

---

## Clock-gating

The tile sits idle far more than it runs -- one matmul, then the CPU goes
back to ordinary RISC-V work for however long until the next one -- so
gating its clock off while idle is the single biggest power lever
available at this integration boundary. The gate sits at the
`tile_mmio`/`systolic_tile` boundary; `systolic_tile.sv` stays
byte-for-byte unmodified.

Gated on `sky130_fd_sc_hd__dlclkp_1`, a real latch-based integrated
clock-gate cell (liberty: `clock_gating_integrated_cell = "latch_posedge"`),
not `assign gclk = clk & en`. A plain AND gate is a well-known glitch
hazard here: `en` depends on `busy`/`y_tile_valid`, which can change
relative to `clk` on any cycle, not just at an edge a raw combinational
gate would be safe to switch on. The latch inside `dlclkp_1` only samples
`GATE` while `CLK` is low, so `GCLK` can only start or stop cleanly
between cycles, never mid-cycle. `rtl/sky130_icg_sim.v` (simulation-only
-- see its own header) documents why the cell is instantiated directly by
name rather than written as an inferred latch+AND idiom and left to
synthesis to figure out.

The enable is not just `busy`, in either direction:

- **Gating off the instant `busy` drops** would strand any results still
  sitting in the output FIFO after the tile finishes a run but before
  software has popped them all (up to `FIFO_DEPTH` beats -- see the
  interleaving note above) with no clock left to advance the FIFO's read
  pointer on each pop.
- **Gating off the instant `busy` is *not yet* asserted** would be one
  cycle too early in the other direction: `tile_ctrl` only samples
  `start` while in `S_IDLE`, so the clock has to still be live on the
  exact cycle `start_r` pulses, not just once `busy` has already gone
  high in response to it.

`tile_clk_en = busy || start_r || y_tile_valid` covers both edges.
Functional correctness of the gating (no dropped starts, no stranded
FIFO entries) is checked in RTL simulation today; the actual power
delta it buys is what the backend A/B run below measures.

---

## The `dmem_re` hazard fix

`cascade_core.v`'s `dmem_we` was already qualified with `!halting`, so a
store from an instruction abandoned mid-pipeline by a halt (ECALL/EBREAK)
cannot take effect. `dmem_re` had no such qualifier -- harmless in the
original SoC, where every memory-mapped read is pure (RAM, UART status,
LED). It stops being harmless here: `Y_DATA_HI`'s read pops a result beat,
and when `halting` freezes the MEM/WB pipeline registers, `mem_valid`/
`mem_re_r` hold their values indefinitely, so an unqualified `dmem_re`
would stay asserted on every cycle after a halt with a load parked in
MEM -- popping the FIFO forever instead of not at all. Fixed by adding the
same `!halting` qualifier `dmem_we` already had. `tile_mmio.v`'s
`Y_DATA_HI` pop logic also edge-detects rather than level-detects `re`, as
a second, independent line of defence against the same class of bug.

---

## Verification

Four independent layers, all green:

| Layer | What it proves | Result |
|---|---|---|
| `tb/tb_tile_mmio.sv` | Register map + skid buffers, checked against `model/golden.py` | PASS (single-pass and 4-pass K-tiled + ReLU cases) |
| Full SoC regression (`tools/runtests.py`) | The CPU/UART/LED path is undisturbed by the new decode and the `dmem_re` fix | 15/15 directed + 53/53 random, cosim-matched against `tools/iss.py` |
| Gate-level regression (`python3 tools/runtests.py --gate`) | The `dmem_re` fix synthesizes correctly | 18/18 cosim-matched against the yosys-synthesized netlist |
| `tests/asm/14_accel_smoke.s` | A real fetched/decoded/executed program reaches the accelerator through the actual pipeline, not a bus-functional harness | PASS (hand-computed identity-weight case) |

Bugs the process actually caught, not just what it was designed to catch:
a reversed byte-packing in the LO/HI register split (found by hand
re-derivation before ever simulating), the `dmem_re` hazard above, an
inter-pass race in the testbench's own stimulus (fixed by polling `busy`
rather than trying to catch a one-cycle `done` pulse), and the FIFO
backpressure deadlock described above.

---

## DFT

No open-source scan-insertion or ATPG tool exists in this flow the way
Yosys and OpenROAD exist for synthesis and place-and-route. Both DFT steps
here are purpose-built against what sky130hd's cell library actually
provides, and both are scoped and verified rather than assumed:

### Scan insertion

sky130hd carries real scan flip-flops (`sky130_fd_sc_hd__sdfxtp/sdfrtp/sdfstp`),
one-for-one with the plain `dfxtp/dfrtp/dfstp` cells `cascade_core` already
synthesizes to -- same D/Q/CLK/reset pins, plus `SCD` (scan data in) and
`SCE` (scan enable), confirmed against the liberty file rather than assumed.
[`dft/insert_scan.py`](../dft/insert_scan.py) replaces every flop instance
with its scan-cell twin and stitches `SCD(i) = Q(i-1)` into a single
1847-flop shift register, operating directly on `write_verilog`'s output
text. What it does not attempt: placement-aware chain reordering (real
tools do that during/after placement; this uses netlist declaration order,
which is what logical scan insertion produces *before* a placer gets to it)
and multi-chain balancing (one chain is reasonable at this design's scale).

**Verified, not assumed:** [`dft/tb_scan_chain.sv`](../dft/tb_scan_chain.sv)
shifts a 1911-bit LFSR sequence through the real 1847-flop chain (extracted
into `scan_chain_only.v`, the same instances/types/stitching as the full
design, minus everything a pure shift depends on nothing) and checks the
delayed sequence bit-for-bit. A deliberately-injected chain break was
confirmed to make this test fail (33/64 mismatches) before trusting its
PASS on the real chain -- see the commit history for that negative control.

### Fault coverage

`ATPG` proper computes a dedicated pattern set that specifically targets
each fault. What [`dft/fault_coverage.py`](../dft/fault_coverage.py)
measures is narrower and says so in its own header: whether the *existing
functional regression* (unchanged RISC-V programs) happens to detect a
sampled single stuck-at fault, via the same gate-level co-simulation
`python3 tools/runtests.py --gate` already runs. Real, meaningful number -- "how exposed
would we be without a dedicated test-pattern set" -- just not the same
claim as ATPG coverage.

**Result: 33.3% (10/30 detected)**, sampling 15 of the netlist's 18,215
candidate fault sites (seed=0; full list of undetected sites in
[`dft/fault_coverage_report.txt`](../dft/fault_coverage_report.txt)).

Read this number for exactly what it is, not what it might look like at
a glance: it exercises only `dft/fault_tests/`'s 3-test subset
(`01_arith`, `03_branch`, `05_loadstore`), not the full 13-program
regression in `tests/asm/` -- trimmed for wall-clock reasons (each of
the 30 evaluations recompiles and re-simulates the gate netlist per
program; the full suite would multiply that cost several times over,
and this run already took 4528s serialised against concurrent host
load). 33.3% characterizes that narrow 3-test subset's exposure, not
this design's overall verification suite -- the honest expectation is
that the full regression would detect meaningfully more, since it
exercises CSR, mul/div, sorting, and hazard paths this subset doesn't
touch at all. Re-running against the full suite (swap
`dft/fault_tests/` for `tests/asm/` in `fault_coverage.py`'s `TESTS_DIR`,
budget for the longer wall clock) is the natural next data point, not
yet done here.

---

## Backend flow (sky130hd)

RTL to GDSII via [OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts)
against the sky130hd platform, config in [`syn/sky130/`](../syn/sky130/)
(`config.mk`, `constraint.sdc`, full run instructions in
[`RUNBOOK.md`](../syn/sky130/RUNBOOK.md)). Synthesis uses the `slang`
frontend so one run reads `cascade_core`'s classic Verilog and
`systolic_tile`'s SystemVerilog together; `CASCADE_TRACE` stays undefined
here for the same reason it does in `syn/yosys/synth.ys` -- what goes to
GDSII is the interface a real chip would have, not the wider
verification one the testbenches use.

**Known limitation, stated up front:** `imem`/`dmem` are plain flop
arrays (no SRAM macro in this flow), overridden from cascade_soc.v's
1024-word default down to 512 via ORFS's `VERILOG_TOP_PARAMS` --
32,768 flops against ~1,847 for the rest of `cascade_core`
(`dft/synth_stat.txt`), sized with 2x margin over the largest existing
test program's real footprint (`tests/asm/13_muldiv_hazard.s`, 262
words). Even reduced, expect area/power below to read as memory-
dominated rather than representative of the core or the accelerator --
a real chip would use a memory compiler / SRAM macro instead. Full
rationale in `syn/sky130/config.mk`'s own comment.

### PPA

**Not yet run.** `syn/sky130/config.mk` and `constraint.sdc` are written
and pre-flight-checked (file list, memory sizing, placement density --
see the comments in `config.mk` for what was verified and how), but the
ORFS toolchain build this flow depends on hadn't finished compiling as
of publishing. `RUNBOOK.md` has the exact commands and the report paths
to pull numbers from once it has. Planned table:

| Metric | Value |
|---|---|
| Clock period (constraint / achieved) | not yet run |
| WNS / TNS | not yet run |
| Cell area | not yet run |
| Die area / utilization | not yet run |
| Power (as-designed, ICG enabled) | not yet run |

### Clock-gating A/B

`tile_mmio`'s clock gate ([see above](#clock-gating)) is designed to be
quantified, not just asserted: two full flow runs, identical except for
`CASCADE_SOC_DISABLE_ICG` (real `dlclkp_1` vs. `tile_gclk = clk`
directly), diffed on `*_power.rpt`. Methodology, the confirmed-real
`VERILOG_DEFINES` mechanism, and the exact commands are in `RUNBOOK.md`.
**Not yet run**, same blocker as the PPA numbers above.

| | ICG enabled | ICG disabled | Delta |
|---|---|---|---|
| Power | not yet run | not yet run | not yet run |

### DRC / LVS signoff

**Not yet run** -- this is the last stage of the flow (`make finish`),
gated on everything above it completing first. `RUNBOOK.md` has the
report paths (`*_drc.rpt` / `*_lvs.rpt`) this section will summarize
once a full run completes.

---

## Ideas not built (explicitly out of scope, not forgotten)

- **DMA/burst accelerator interface.** Polled MMIO is the right scope for a
  single-master SoC (see above); a second bus master would change that
  calculus.
- **Multiple scan chains** for chain-length balancing during ATPG-style test
  application -- one chain is fine at ~1850 flops, would not be at 100k+.
- **UPF-driven multi-voltage power domains.** The clock-gating done here is
  activity-based power reduction on one domain, not the isolation/retention
  machinery real multi-voltage designs need.
