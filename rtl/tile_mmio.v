`timescale 1ns / 1ps
//======================================================================
// tile_mmio -- register-mapped bus adapter for one systolic_tile.
//
// Wraps the ROWS=COLS=8 tile (the board-proven configuration from the
// systolic-tile repo, unmodified) behind the same combinational-read /
// synchronous-write register interface cascade_soc already uses for its
// UART and LED ports. Software drives a matmul with ordinary loads and
// stores; nothing here is a bus fabric, there is exactly one master.
//
// Register map (byte offset from the region base; region select and
// word decode are cascade_soc's job, not this module's -- see `sel`)
//
//   0x00 CTRL       W   [3]=relu [2]=last_pass [1]=first_pass [0]=start
//   0x04 STATUS     R   see the STATUS bit list below
//   0x08 CFG_M_LEN  W   [15:0]
//   0x0C CFG_MULT   W   [15:0]
//   0x10 CFG_SHIFT  W   [5:0]
//   0x14 CFG_BIAS0  W   column 0 bias, signed 32-bit
//   0x18 CFG_BIAS1
//   0x1C CFG_BIAS2
//   0x20 CFG_BIAS3
//   0x24 CFG_BIAS4
//   0x28 CFG_BIAS5
//   0x2C CFG_BIAS6
//   0x30 CFG_BIAS7
//   0x34 W_DATA_LO  W   weight lanes [3:0], 8b each, lane 0 in bits[7:0]
//   0x38 W_DATA_HI  W   weight lanes [7:4] -- writing HI commits the beat
//   0x3C A_DATA_LO  W   activation lanes [3:0]
//   0x40 A_DATA_HI  W   activation lanes [7:4] -- writing HI commits the beat
//   0x44 Y_DATA_LO  R   result lanes [3:0] -- pure peek, no side effect
//   0x48 Y_DATA_HI  R   result lanes [7:4] -- *reading* HI pops the beat
//
// STATUS bit layout
//   [0] busy     -- tile.busy
//   [1] done     -- tile.done
//   [2] w_rdy    -- this adapter can accept a new weight beat (push it now)
//   [3] a_rdy    -- this adapter can accept a new activation beat
//   [4] y_valid  -- a result beat is waiting to be popped
//   [5] y_last   -- meaningful only when y_valid=1
//   [6] sat_hit  -- meaningful only when y_valid=1: this beat clamped
//
// Push/pop protocol
// ------------------
// Software must poll STATUS.w_rdy (resp. a_rdy) high *before* writing a
// beat, exactly the way it already polls the UART's tx_busy before a
// character write. That contract alone would race if the adapter simply
// pulsed w_valid for one cycle on the HI write: if the tile's own w_ready
// happened to drop between the poll and the write, the beat would be
// silently dropped. Instead each push port is a one-entry skid buffer:
//
//   W_DATA_HI write -> w_pend <= 1            (beat posted, w_rdy drops)
//   w_valid = w_pend, w_data = the shadow reg
//   tile accepts (w_valid && w_ready) -> w_pend <= 0   (w_rdy returns)
//
// This is correct regardless of exactly when the tile accepts the beat:
// the posted beat holds w_valid high on its own until the tile takes it,
// with no dependence on software's poll-to-write timing. The pop port
// (Y_DATA) is the mirror image: y_ready pulses for one cycle when
// Y_DATA_HI is *read*, so a peek at Y_DATA_LO alone is side-effect-free.
//
// Why LO/HI split at all: each beat is COLS*8 = 64 bits, twice the 32-bit
// bus width. This is IO-space MMIO poked one word at a time by ordinary
// `sw`/`lw`, not a burst interface -- see docs/architecture.md for why
// that scope was chosen over AXI-DMA for a first integration.
//======================================================================
`default_nettype none

module tile_mmio (
    input  wire        clk,
    input  wire        rst_n,

    // ---- register bus (already decoded to "this transaction is mine") --
    input  wire         sel,       // is_io && region bit; qualifies we/re
    input  wire  [7:0]  addr,      // byte offset within the region
    input  wire  [31:0] wdata,
    input  wire         we,        // full-word write (matches cascade_soc's
                                    // existing wstrb[0]-only convention)
    input  wire         re,
    output reg   [31:0] rdata
);

    localparam int ROWS  = 8;
    localparam int COLS  = 8;
    localparam int ACC_W = 32;

    // ------------------------------------------------------------------
    // word offsets (addr[7:2]) -- one case arm per register
    // ------------------------------------------------------------------
    localparam [5:0]
        W_CTRL      = 6'h00,   // 0x00 >> 2
        W_STATUS    = 6'h01,   // 0x04
        W_M_LEN     = 6'h02,   // 0x08
        W_MULT      = 6'h03,   // 0x0C
        W_SHIFT     = 6'h04,   // 0x10
        W_BIAS0     = 6'h05,   // 0x14
        W_BIAS1     = 6'h06,
        W_BIAS2     = 6'h07,
        W_BIAS3     = 6'h08,
        W_BIAS4     = 6'h09,
        W_BIAS5     = 6'h0A,
        W_BIAS6     = 6'h0B,
        W_BIAS7     = 6'h0C,   // 0x30
        W_WDATA_LO  = 6'h0D,   // 0x34
        W_WDATA_HI  = 6'h0E,   // 0x38
        W_ADATA_LO  = 6'h0F,   // 0x3C
        W_ADATA_HI  = 6'h10,   // 0x40
        W_YDATA_LO  = 6'h11,   // 0x44
        W_YDATA_HI  = 6'h12;   // 0x48

    wire [5:0] widx = addr[7:2];
    wire       wr   = sel && we;
    wire       rd   = sel && re;

    // ------------------------------------------------------------------
    // CTRL -- start/first_pass/last_pass/relu are one-cycle pulses on the
    // write, exactly mirroring how tb_systolic_tile and the FPGA self-test
    // drive the tile: assert with the write, tile_ctrl samples them once.
    // ------------------------------------------------------------------
    reg        start_r, first_pass_r, last_pass_r, relu_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            start_r      <= 1'b0;
            first_pass_r <= 1'b0;
            last_pass_r  <= 1'b0;
            relu_r       <= 1'b0;
        end else begin
            start_r      <= wr && (widx == W_CTRL) && wdata[0];
            first_pass_r <= wr && (widx == W_CTRL) && wdata[1];
            last_pass_r  <= wr && (widx == W_CTRL) && wdata[2];
            relu_r       <= wr && (widx == W_CTRL) && wdata[3];
        end
    end

    // ------------------------------------------------------------------
    // CFG registers -- plain level-held storage, live for as long as the
    // current run needs them. cfg_relu is folded into CTRL above instead
    // of held here since every other cfg_* is a per-run constant but relu
    // conceptually toggles with the same cadence as start.
    // ------------------------------------------------------------------
    reg  [15:0]            m_len_r, mult_r;
    reg  [5:0]             shift_r;
    reg  [ACC_W-1:0]       bias_r [0:COLS-1];
    reg                    cfg_relu_r;

    integer bi;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_len_r    <= 16'd0;
            mult_r     <= 16'd0;
            shift_r    <= 6'd0;
            cfg_relu_r <= 1'b0;
            for (bi = 0; bi < COLS; bi = bi + 1) bias_r[bi] <= {ACC_W{1'b0}};
        end else begin
            if (wr && widx == W_M_LEN) m_len_r <= wdata[15:0];
            if (wr && widx == W_MULT)  mult_r  <= wdata[15:0];
            if (wr && widx == W_SHIFT) shift_r <= wdata[5:0];
            if (wr && widx == W_CTRL)  cfg_relu_r <= wdata[3];
            if (wr && widx == W_BIAS0) bias_r[0] <= wdata;
            if (wr && widx == W_BIAS1) bias_r[1] <= wdata;
            if (wr && widx == W_BIAS2) bias_r[2] <= wdata;
            if (wr && widx == W_BIAS3) bias_r[3] <= wdata;
            if (wr && widx == W_BIAS4) bias_r[4] <= wdata;
            if (wr && widx == W_BIAS5) bias_r[5] <= wdata;
            if (wr && widx == W_BIAS6) bias_r[6] <= wdata;
            if (wr && widx == W_BIAS7) bias_r[7] <= wdata;
        end
    end

    wire [COLS*ACC_W-1:0] cfg_bias;
    genvar gb;
    generate
        for (gb = 0; gb < COLS; gb = gb + 1) begin : g_bias_pack
            assign cfg_bias[gb*ACC_W +: ACC_W] = bias_r[gb];
        end
    endgenerate

    // ------------------------------------------------------------------
    // weight / activation push ports -- one-entry skid buffers, see the
    // protocol note in the header comment.
    // ------------------------------------------------------------------
    reg [31:0] w_lo_r, a_lo_r;
    reg        w_pend, a_pend;
    reg [COLS*8-1:0] w_shadow;
    reg [ROWS*8-1:0] a_shadow;

    wire w_tile_ready, a_tile_ready;   // from the tile, driven below
    wire w_valid = w_pend;
    wire a_valid = a_pend;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_lo_r <= 32'd0;
            a_lo_r <= 32'd0;
        end else begin
            if (wr && widx == W_WDATA_LO) w_lo_r <= wdata;
            if (wr && widx == W_ADATA_LO) a_lo_r <= wdata;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_pend   <= 1'b0;
            w_shadow <= {(COLS*8){1'b0}};
        end else if (wr && widx == W_WDATA_HI) begin
            // A HI write while a previous beat is still pending would lose
            // that beat; software's contract (poll w_rdy first) rules this
            // out, so it is not special-cased -- see the protocol note.
            //
            // No per-byte reversal needed: lane L already lives at bit
            // [L*8 +: 8] of the packed bus (golden.py:pack_lanes), which is
            // exactly the natural byte layout of a 32-bit word. HI simply
            // becomes the upper half, LO the lower half.
            w_pend   <= 1'b1;
            w_shadow <= {wdata, w_lo_r};
        end else if (w_valid && w_tile_ready) begin
            w_pend <= 1'b0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_pend   <= 1'b0;
            a_shadow <= {(ROWS*8){1'b0}};
        end else if (wr && widx == W_ADATA_HI) begin
            a_pend   <= 1'b1;
            a_shadow <= {wdata, a_lo_r};   // same natural layout as w_shadow above
        end else if (a_valid && a_tile_ready) begin
            a_pend <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // result pop port -- Y_DATA_LO is a pure peek; Y_DATA_HI's *read*
    // pulses y_ready for one cycle, popping the beat the tile is holding.
    // ------------------------------------------------------------------
    wire                y_tile_valid;
    wire [COLS*8-1:0]   y_tile_data;
    wire                y_tile_last;
    wire                y_tile_sat;
    reg                 y_pop_pulse;
    reg                 y_rd_prev;

    // Edge-detected, not level-detected: cascade_core's dmem_re is
    // qualified with !halting precisely so a load cannot sit in MEM
    // forever re-asserting `re` after the core halts (see the comment on
    // dmem_re in cascade_core.v). This edge detector is the belt to that
    // suspenders -- it caps the pop at exactly one beat even if `re` were
    // ever held high across multiple cycles by some other bus master this
    // adapter does not know about, rather than trusting a single upstream
    // invariant to hold forever.
    wire y_rd_now = rd && (widx == W_YDATA_HI);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y_pop_pulse <= 1'b0;
            y_rd_prev   <= 1'b0;
        end else begin
            y_pop_pulse <= y_rd_now && !y_rd_prev;
            y_rd_prev   <= y_rd_now;
        end
    end

    wire y_ready_to_tile = y_pop_pulse;

    // ------------------------------------------------------------------
    // clock gating -- the tile sits idle far more than it runs (one
    // matmul, then the CPU goes back to ordinary RISC-V work for however
    // long until the next one), so gating its clock off while idle is the
    // single biggest power lever available at this integration boundary.
    // systolic_tile.sv stays byte-for-byte unmodified: the gate sits at
    // the tile_mmio/systolic_tile boundary, not inside it.
    //
    // Gated on sky130_fd_sc_hd__dlclkp_1, a real latch-based integrated
    // clock gate (liberty: clock_gating_integrated_cell = "latch_posedge"),
    // not `assign gclk = clk & en` -- a plain AND gate is a well-known
    // glitch hazard here, because `en` below depends on `busy`/`y_tile_valid`,
    // which can change relative to clk on any cycle, not just at an edge a
    // raw combinational gate would be safe to switch on. The latch inside
    // dlclkp_1 only samples GATE while CLK is low, so GCLK can only start
    // or stop cleanly between cycles, never mid-cycle. See rtl/sky130_icg_sim.v
    // for why the cell is instantiated directly (by name) rather than
    // written as an inferred latch+AND idiom and left to synthesis.
    //
    // The enable is not just `busy`: gating off the instant busy drops
    // would strand any results still sitting in the output FIFO after the
    // tile finishes a run but before software has popped them all (up to
    // FIFO_DEPTH beats, M > FIFO_DEPTH is the normal case -- see the
    // interleaving note on the push loop above) with no clock left to
    // advance the FIFO's read pointer on each pop. And gating off the
    // instant busy is *asserted* would be one cycle too early in the
    // other direction: tile_ctrl only samples `start` while in S_IDLE, so
    // the clock has to still be live on the exact cycle start_r pulses,
    // not just once busy has already gone high in response to it.
    wire busy, done;
    wire tile_clk_en = busy || start_r || y_tile_valid;
    wire tile_gclk;

`ifdef CASCADE_SOC_DISABLE_ICG
    // Measurement-only escape hatch: synthesise and take this exact
    // design through place-and-route with the gate bypassed, so the
    // power report is a real A/B measurement against the same netlist
    // otherwise, not a comparison against a different design. Not a real
    // operating mode -- nothing defines this outside that one flow run.
    assign tile_gclk = clk;
`else
    sky130_fd_sc_hd__dlclkp_1 u_tile_icg (
        .CLK  (clk),
        .GATE (tile_clk_en),
        .GCLK (tile_gclk)
    );
`endif

    systolic_tile #(
        .ROWS       (ROWS),
        .COLS       (COLS),
        .ACC_W      (ACC_W),
        .MAX_M      (256),
        .FIFO_DEPTH (8)
    ) u_tile (
        .clk        (tile_gclk),
        .rst_n      (rst_n),
        .start      (start_r),
        .first_pass (first_pass_r),
        .last_pass  (last_pass_r),
        .cfg_m_len  (m_len_r),
        .cfg_mult   (mult_r),
        .cfg_shift  (shift_r),
        .cfg_relu   (cfg_relu_r),
        .cfg_bias   (cfg_bias),
        .busy       (busy),
        .done       (done),
        .w_valid    (w_valid),
        .w_ready    (w_tile_ready),
        .w_data     (w_shadow),
        .a_valid    (a_valid),
        .a_ready    (a_tile_ready),
        .a_data     (a_shadow),
        .y_valid    (y_tile_valid),
        .y_ready    (y_ready_to_tile),
        .y_data     (y_tile_data),
        .y_last     (y_tile_last),
        .sat_hit    (y_tile_sat)
    );

    // ------------------------------------------------------------------
    // register read mux
    // ------------------------------------------------------------------
    wire [31:0] status_word = {25'd0,           // [31:7] reserved
                                y_tile_sat,      // [6]
                                y_tile_last,     // [5]
                                y_tile_valid,    // [4]
                                !a_pend,         // [3] a_rdy
                                !w_pend,         // [2] w_rdy
                                done,            // [1]
                                busy};           // [0]

    // Same natural layout as the push ports: no per-byte reversal, LO is
    // simply the lower half of the packed bus and HI the upper half.
    wire [31:0] y_lo_word = y_tile_data[31:0];
    wire [31:0] y_hi_word = y_tile_data[63:32];

    // Bias readback goes through the flat cfg_bias wire rather than
    // indexing the bias_r array directly: a variable part-select on a
    // packed vector has an exact sensitivity list, whereas Icarus (rightly,
    // if conservatively) treats any array-element read inside `always @*`
    // as depending on the whole array.
    wire is_bias_word = (widx >= W_BIAS0) && (widx <= W_BIAS7);
    wire [31:0] bias_rd_word = cfg_bias[(widx - W_BIAS0)*ACC_W +: ACC_W];

    always @(*) begin
        if (is_bias_word) begin
            rdata = bias_rd_word;
        end else begin
            case (widx)
                W_STATUS:   rdata = status_word;
                W_M_LEN:    rdata = {16'd0, m_len_r};
                W_MULT:     rdata = {16'd0, mult_r};
                W_SHIFT:    rdata = {26'd0, shift_r};
                W_YDATA_LO: rdata = y_lo_word;
                W_YDATA_HI: rdata = y_hi_word;
                default:    rdata = 32'd0;
            endcase
        end
    end

endmodule

`default_nettype wire
