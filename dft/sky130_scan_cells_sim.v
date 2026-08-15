`timescale 1ns / 1ps
//------------------------------------------------------------------------
// sky130_scan_cells_sim.v -- SIMULATION-ONLY stand-in models.
//
// This is not part of the sky130hd PDK: those Verilog behavioural models
// (as opposed to the liberty/lef/gds/cdl views already used for
// synthesis and would-be place-and-route) are not present in this ORFS
// install. Writing faithful models for the ~80 combinational cell types
// cascade_core synthesises to would be a large, error-prone undertaking
// in its own right, and is not needed here: scan-chain shifting depends
// on exactly two cell types (sky130_fd_sc_hd__sdfrtp_1, sdfstp_2 -- the
// only flop cells this design actually uses, confirmed against
// dft/synth_stat.txt) and, in scan mode, on nothing else at all -- SCE=1
// selects SCD unconditionally, so D and everything feeding it is dead
// for the duration of a shift. dft/insert_scan.py's scan_chain_only.v
// output exploits exactly that to isolate chain-stitching correctness
// from the surrounding combinational cloud.
//
// Pin behaviour matches the liberty test_cell() description: an async,
// active-low RESET_B/SET_B takes priority over everything; otherwise SCE
// selects the scan input (SCD) over the functional input (D). Confirmed
// against the real netlist that RESET_B and SET_B are driven by the same
// rst_n net cascade_core uses throughout (dfstp is chosen by ABC only
// for the handful of flops whose reset *value* is 1, e.g. bit 0 of the
// NOP instruction latched into if_id_instr -- not a different reset
// source), which is what scan_chain_only.v relies on when it ties both
// pins to one shared rst_n.
//------------------------------------------------------------------------
`default_nettype none

module sky130_fd_sc_hd__sdfrtp_1 (CLK, D, Q, RESET_B, SCD, SCE);
    input  wire CLK, D, RESET_B, SCD, SCE;
    output reg  Q;
    always @(posedge CLK or negedge RESET_B) begin
        if (!RESET_B) Q <= 1'b0;
        else          Q <= SCE ? SCD : D;
    end
endmodule

module sky130_fd_sc_hd__sdfstp_2 (CLK, D, Q, SET_B, SCD, SCE);
    input  wire CLK, D, SET_B, SCD, SCE;
    output reg  Q;
    always @(posedge CLK or negedge SET_B) begin
        if (!SET_B) Q <= 1'b1;
        else        Q <= SCE ? SCD : D;
    end
endmodule

`default_nettype wire
