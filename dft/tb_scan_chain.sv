`timescale 1ns / 1ps
//------------------------------------------------------------------------
// tb_scan_chain -- shift-in/shift-out integrity test for scan_chain_only.
//
// The standard DFT "flush test": shift a known bit sequence into scan_in
// with scan_en held high, and check that the same sequence comes back out
// of scan_out exactly CHAIN_LEN cycles later. That single equality is a
// strong check on the whole chain at once -- a broken link reads back a
// stuck value, a mis-stitched link (wrong previous-Q wired to some
// flop's SCD) reorders bits so the delayed sequence stops matching, and a
// chain of the wrong length drifts out of alignment with every bit after
// the first mismatch. Passing this does not require trusting any single
// flop in isolation.
//
// The pattern is a plain LFSR rather than $random, matching
// tb_systolic_tile.sv's reasoning: identical stimulus on every simulator
// in the flow. Long enough (CHAIN_LEN + GUARD, period 2^16-1) to visit
// both values at every chain position at least once.
//------------------------------------------------------------------------
`default_nettype none

`define CHAIN_LEN 1847   // dft/insert_scan.py's reported flop count --
                          // regenerate this if cascade_core's RTL changes
                          // enough to change the flop count.
`define GUARD     64

module tb_scan_chain;

    localparam int LEN = `CHAIN_LEN + `GUARD;

    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic rst_n, scan_en, scan_in;
    wire  scan_out;

    scan_chain_only dut (
        .clk      (clk),
        .rst_n    (rst_n),
        .scan_en  (scan_en),
        .scan_in  (scan_in),
        .scan_out (scan_out)
    );

    logic [15:0] lfsr;
    logic        pattern [0:LEN-1];
    logic        captured[0:LEN-1];

    int i, errors;

    initial begin
        lfsr = 16'hACE1;
        for (i = 0; i < LEN; i = i + 1) begin
            pattern[i] = lfsr[0];
            lfsr = {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
        end

        rst_n = 1'b0; scan_en = 1'b0; scan_in = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        scan_en = 1'b1;
        for (i = 0; i < LEN; i = i + 1) begin
            @(negedge clk);
            scan_in     = pattern[i];
            captured[i] = scan_out;   // pre-edge value: what shifted out
                                      // as a result of cycle i-1's edge
        end

        errors = 0;
        for (i = `CHAIN_LEN; i < LEN; i = i + 1) begin
            if (captured[i] !== pattern[i - `CHAIN_LEN]) begin
                errors = errors + 1;
                if (errors <= 12)
                    $display("  FAIL bit %0d: scan_out=%b want %b (input bit %0d)",
                             i, captured[i], pattern[i - `CHAIN_LEN], i - `CHAIN_LEN);
            end
        end

        $display("");
        $display("=== tb_scan_chain: %0d-flop chain, %0d bits shifted ===",
                 `CHAIN_LEN, LEN);
        $display("    bits compared  : %0d", LEN - `CHAIN_LEN);
        if (errors == 0) $display("    RESULT: PASS");
        else             $display("    RESULT: FAIL (%0d errors)", errors);
        $display("");
        $finish;
    end

    initial begin
        #100_000;
        $display("    RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
