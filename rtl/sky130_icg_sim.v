`timescale 1ns / 1ps
//------------------------------------------------------------------------
// sky130_icg_sim.v -- SIMULATION-ONLY model of sky130_fd_sc_hd__dlclkp_1.
//
// Same situation as dft/sky130_scan_cells_sim.v: the PDK's Verilog
// behavioural models aren't present in this ORFS install, only the
// liberty/lef/gds views used for synthesis and P&R. This lives in rtl/,
// alongside real RTL, specifically so tools/runtests.py's glob-all-of-
// rtl/ picks it up automatically for the full-SoC regression -- it must
// NOT reach any real synthesis flow. synth.ys and dft/synth_sky130.ys
// are naturally safe: both name their source files explicitly rather
// than globbing, so this file is simply never in their list.
// syn/sky130/config.mk *does* glob rtl/ (that's the point -- the ASIC
// config should pick up new RTL automatically), so it filters this file
// back out by name explicitly; see the comment there. Don't drop that
// filter without putting an equivalent exclusion in its place. There,
// tile_mmio.v's direct instantiation of sky130_fd_sc_hd__dlclkp_1
// resolves against the real liberty cell (already `read_liberty`'d
// before `read_verilog`), not this file.
//
// Liberty for the real cell declares clock_gating_integrated_cell:
// "latch_posedge" -- a transparent, negative-level-sensitive latch
// capturing GATE while CLK is low, so GATE can change freely during the
// CLK-high phase without ever producing a runt pulse on GCLK. That is
// exactly what rtl/tile_mmio.v's gating condition needs: `busy` can (and
// does) change mid-cycle relative to when software last touched CTRL.
//------------------------------------------------------------------------
`default_nettype none

module sky130_fd_sc_hd__dlclkp_1 (GCLK, GATE, CLK);
    input  wire GATE, CLK;
    output wire GCLK;
    reg         gate_latched;

    always @(*) if (!CLK) gate_latched = GATE;
    assign GCLK = CLK & gate_latched;
endmodule

`default_nettype wire
