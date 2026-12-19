`timescale 1ns/1ps

module tb_out_fifo #(parameter int DEPTH = 5);
    logic clk = 0, rst_n = 1, wr_en = 0, rd_ready = 0;
    logic [7:0] wr_data = '0;
    wire stall, rd_valid;
    wire [7:0] rd_data;
    logic [7:0] model [0:DEPTH-1];
    int used = 0, checks = 0, seq = 0;
    logic [31:0] state = 32'h59b6facd;

    out_fifo #(.W(8), .DEPTH(DEPTH)) dut (.*);

    task automatic check;
        if (stall !== (used >= DEPTH-2) || rd_valid !== (used != 0))
            $fatal(1, "depth %0d check %0d: handshake (occupancy %0d)", DEPTH, checks, used);
        if (used != 0 && rd_data !== model[0])
            $fatal(1, "depth %0d check %0d: data %h != %h", DEPTH, checks, rd_data, model[0]);
        checks++;
    endtask

    task automatic step(input bit send, input bit receive);
        bit take_write;
        wr_en = send && used < DEPTH-2;
        rd_ready = receive;
        wr_data = 8'(seq++);
        take_write = wr_en;
        #1;
        check();
        if (receive && used > 0) begin
            for (int i = 1; i < used; i++) model[i-1] = model[i];
            used--;
        end
        if (take_write) begin
            model[used] = wr_data;
            used++;
        end
        clk = 1;
        #1;
        check();
        clk = 0;
    endtask

    initial begin
        #1 rst_n = 0;
        #1 rst_n = 1;
        repeat (2 * DEPTH + 2) begin
            step(1, 0);
            step(0, 1);
        end
        repeat (500) begin
            state = {state[30:0], state[31] ^ state[21] ^ state[1] ^ state[0]};
            step(state[8], state[13]);
        end
        repeat (DEPTH) step(0, 1);
        $display("PASS out_fifo DEPTH=%0d checks=%0d", DEPTH, checks);
        $finish;
    end
endmodule
