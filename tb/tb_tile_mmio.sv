`timescale 1ns / 1ps
//------------------------------------------------------------------------
// tb_tile_mmio -- self-checking bus-functional test of the MMIO adapter.
//
// Drives tile_mmio exactly the way cascade_soc's MEM stage does: an
// address, wdata, one-cycle we/re pulses, and a combinational rdata. This
// is deliberately a level below the full SoC -- it proves the register
// map and the push/pop skid buffers are wired correctly without needing a
// RISC-V program to generate the bus traffic. tests/asm/14_accel_smoke.s
// covers the "does a real program reach it" question separately.
//
// systolic_tile itself is unmodified from systolic-tile and already has
// an exhaustive testbench there; this one exists to catch integration
// bugs (byte packing across the LO/HI split, decode aliasing, skid-buffer
// races), not to re-prove the array's arithmetic. Vectors come from
// model/gen_case.py, which reuses golden.py verbatim -- same rule as
// every other testbench in this family: stimulus and expected results
// both come from the model, never hand-typed.
//
// Run: python3 model/gen_case.py && iverilog -g2012 -o build/tb_tile_mmio \
//        tb/tb_tile_mmio.sv rtl/tile_mmio.v rtl/systolic_tile.sv \
//        rtl/pe_array.sv rtl/mac_pe.sv rtl/skew_buffer.sv \
//        rtl/accum_bank.sv rtl/requant.sv rtl/out_fifo.sv rtl/tile_ctrl.sv \
//        rtl/sky130_icg_sim.v \
//      && vvp build/tb_tile_mmio +case=tb/vectors/basic
//------------------------------------------------------------------------
`default_nettype none

module tb_tile_mmio;

    localparam int ROWS = 8;
    localparam int COLS = 8;
    localparam int MAXB = 8192;

    // -------------------------------------------------------------- clock
    logic clk = 1'b0;
    always #5 clk = ~clk;                       // 100 MHz
    logic rst_n;

    // --------------------------------------------------------------- DUT
    logic        sel, we, re;
    logic [7:0]  addr;
    logic [31:0] wdata;
    wire  [31:0] rdata;

    tile_mmio dut (
        .clk   (clk),
        .rst_n (rst_n),
        .sel   (sel),
        .addr  (addr),
        .wdata (wdata),
        .we    (we),
        .re    (re),
        .rdata (rdata)
    );

    // register byte offsets -- must match tile_mmio.v exactly
    localparam [7:0]
        A_CTRL      = 8'h00,
        A_STATUS    = 8'h04,
        A_M_LEN     = 8'h08,
        A_MULT      = 8'h0C,
        A_SHIFT     = 8'h10,
        A_BIAS0     = 8'h14,
        A_WDATA_LO  = 8'h34,
        A_WDATA_HI  = 8'h38,
        A_ADATA_LO  = 8'h3C,
        A_ADATA_HI  = 8'h40,
        A_YDATA_LO  = 8'h44,
        A_YDATA_HI  = 8'h48;

    // ---------------------------------------------------------- bus tasks
    // Driven and sampled on negedge, matching tb_systolic_tile's discipline:
    // every input is stable across the following posedge, and a #1 settle
    // after driving lets tile_mmio's combinational rdata catch up before
    // it is read.
    task automatic wr_reg(input [7:0] a, input [31:0] d);
        begin
            @(negedge clk);
            sel = 1'b1; addr = a; wdata = d; we = 1'b1; re = 1'b0;
            @(negedge clk);
            sel = 1'b0; we = 1'b0;
        end
    endtask

    task automatic rd_reg(input [7:0] a, output [31:0] d);
        begin
            @(negedge clk);
            sel = 1'b1; addr = a; we = 1'b0; re = 1'b1;
            #1;
            d = rdata;
            @(negedge clk);
            sel = 1'b0; re = 1'b0;
        end
    endtask

    logic [31:0] status_word;

    task automatic poll_status;
        begin
            rd_reg(A_STATUS, status_word);
        end
    endtask

    // -------------------------------------------------------- data tasks
    task automatic push_w(input [COLS*8-1:0] beat);
        begin
            status_word = 32'd0;
            while (!status_word[2]) poll_status; // wait w_rdy
            wr_reg(A_WDATA_LO, beat[31:0]);
            wr_reg(A_WDATA_HI, beat[63:32]);
        end
    endtask

    task automatic push_a(input [ROWS*8-1:0] beat);
        begin
            status_word = 32'd0;
            while (!status_word[3]) poll_status; // wait a_rdy
            wr_reg(A_ADATA_LO, beat[31:0]);
            wr_reg(A_ADATA_HI, beat[63:32]);
        end
    endtask

    // Non-blocking: one status check, and only pops if a beat is already
    // waiting. `got` tells the caller whether beat/y_last/sat_hit are
    // valid. This is what lets the stimulus loop below interleave pops
    // with pushes instead of choosing between them -- see the comment on
    // why that interleaving is not optional once M exceeds FIFO_DEPTH.
    task automatic try_pop_y(output got, output [COLS*8-1:0] beat,
                             output y_last, output sat_hit);
        logic [31:0] lo, hi;
        begin
            poll_status;
            got = status_word[4];
            if (got) begin
                y_last  = status_word[5];
                sat_hit = status_word[6];
                rd_reg(A_YDATA_LO, lo);
                rd_reg(A_YDATA_HI, hi);   // the read itself pops the beat
                beat = {hi, lo};
            end
        end
    endtask

    // Blocking pop, built on try_pop_y: used for the final drain once no
    // more pushing is happening, where waiting is the correct thing to do.
    task automatic pop_y(output [COLS*8-1:0] beat, output y_last, output sat_hit);
        logic got;
        begin
            got = 1'b0;
            while (!got) try_pop_y(got, beat, y_last, sat_hit);
        end
    endtask

    // Shared by both the opportunistic pops during the activation-push
    // loop and the final drain loop, so a beat is checked against the
    // model in exactly one place regardless of when it was popped.
    task automatic check_beat(input [COLS*8-1:0] beat, input y_last, input sat_hit);
        begin
            if (beat !== y_mem[y_count]) begin
                errors = errors + 1;
                $display("  FAIL beat %0d: got %h want %h",
                         y_count, beat, y_mem[y_count]);
            end
            if (y_last !== (y_count == M - 1)) begin
                errors = errors + 1;
                $display("  FAIL beat %0d: y_last=%b want %b",
                         y_count, y_last, (y_count == M - 1));
            end
            if (sat_hit !== sat_mem[y_count]) begin
                errors = errors + 1;
                $display("  FAIL beat %0d: sat_hit=%b want %b",
                         y_count, sat_hit, sat_mem[y_count]);
            end
            y_count = y_count + 1;
        end
    endtask

    // ---------------------------------------------------------- vectors
    string                 casedir;
    logic [15:0]           meta     [0:6];
    logic [ROWS*8-1:0]     a_mem    [0:MAXB-1];
    logic [COLS*8-1:0]     w_mem    [0:MAXB-1];
    logic [COLS*32-1:0]    bias_mem [0:0];
    logic [COLS*8-1:0]     y_mem    [0:MAXB-1];

    logic                  sat_mem  [0:MAXB-1];

    int M, K, N, PASSES, MULT, SHIFT, RELU;
    int p, j, y_count, errors;
    logic              got;
    logic [COLS*8-1:0] got_beat;
    logic              got_last, got_sat;

    initial begin
        errors = 0; y_count = 0;
        sel = 1'b0; we = 1'b0; re = 1'b0; addr = 8'd0; wdata = 32'd0;

        if (!$value$plusargs("case=%s", casedir)) casedir = "tb/vectors/basic";

        $readmemh({casedir, "/meta.hex"}, meta);
        M      = meta[0];  K     = meta[1];  N    = meta[2];
        PASSES = meta[3];  MULT  = meta[4];  SHIFT = meta[5];  RELU = meta[6];

        $readmemh({casedir, "/a.hex"},    a_mem, 0, PASSES*M - 1);
        $readmemh({casedir, "/w.hex"},    w_mem, 0, PASSES*ROWS - 1);
        $readmemh({casedir, "/bias.hex"}, bias_mem);
        $readmemh({casedir, "/y.hex"},    y_mem,   0, M - 1);
        $readmemh({casedir, "/sat.hex"},  sat_mem, 0, M - 1);

        $display("");
        $display("=== tb_tile_mmio : %0s ===", casedir);
        $display("    M=%0d K=%0d N=%0d passes=%0d mult=%0d shift=%0d relu=%0d",
                 M, K, N, PASSES, MULT, SHIFT, RELU);

        rst_n = 1'b0;
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // one-time config -- CTRL's relu bit and the start/first/last
        // pulses are issued per pass in the loop below.
        wr_reg(A_M_LEN, {16'd0, M[15:0]});
        wr_reg(A_MULT,  {16'd0, MULT[15:0]});
        wr_reg(A_SHIFT, {26'd0, SHIFT[5:0]});
        for (j = 0; j < COLS; j = j + 1)
            wr_reg(A_BIAS0 + j[7:0]*4, bias_mem[0][j*32 +: 32]);

        for (p = 0; p < PASSES; p = p + 1) begin
            wr_reg(A_CTRL, {28'd0, RELU[0], (p == PASSES-1), (p == 0), 1'b1});
            for (j = 0; j < ROWS; j = j + 1) push_w(w_mem[p*ROWS + j]);

            // Results are released only on the last pass (systolic_tile.sv),
            // and FIFO_DEPTH is 8. A_DATA pushes for the last pass do not
            // wait on anything downstream, so if M > FIFO_DEPTH and nothing
            // pops in the meantime, the output FIFO fills, systolic_tile's
            // array-wide `stall` freezes `en`, and a_ready never returns --
            // the host is waiting to finish pushing before it starts
            // popping, and the tile is waiting to be popped before it can
            // accept more. A non-blocking pop after every push breaks that:
            // harmless on passes that release nothing (try_pop_y just finds
            // y_valid=0 and returns), and on the last pass it drains the
            // FIFO exactly as fast as real polling firmware would need to.
            for (j = 0; j < M; j = j + 1) begin
                push_a(a_mem[p*M + j]);
                try_pop_y(got, got_beat, got_last, got_sat);
                if (got) check_beat(got_beat, got_last, got_sat);
            end

            // tile_ctrl only samples `start` in S_IDLE (tile_ctrl.sv), and
            // stays busy through LOADW/COMMIT/COMPUTE/DRAIN for the whole
            // pass. Firing the next pass's CTRL write before this one has
            // fully drained lands on a cycle tile_ctrl isn't listening on
            // -- the pulse is silently dropped and the tile never starts
            // the next pass. A level-poll on busy (rather than trying to
            // catch `done`, which is a single-cycle pulse a polling loop
            // can step right over) is also how real firmware would
            // actually synchronise with this bus.
            status_word = 32'd1;
            while (status_word[0]) poll_status; // wait while busy
        end

        // Mop up whatever the interleaved pops above did not already
        // drain (blocking now is correct: nothing is being pushed anymore).
        while (y_count < M) begin
            pop_y(got_beat, got_last, got_sat);
            check_beat(got_beat, got_last, got_sat);
        end

        $display("    beats checked  : %0d / %0d", y_count, M);
        if (errors == 0) $display("    RESULT: PASS");
        else             $fatal(1, "    RESULT: FAIL (%0d errors)", errors);
        $display("");
        $finish;
    end

    initial begin
        #2_000_000;
        $display("    RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
