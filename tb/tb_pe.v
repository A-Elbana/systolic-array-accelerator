//`timescale 1ns/1ps
module tb_pe;
    reg         clk = 0, rst_n = 1;
    reg         stall = 0, clear_acc = 0, drain_en = 0;
    reg  [7:0]  pix_in = 0, w_in = 0;
    reg         v_in = 0;
    reg  [23:0] drain_in = 0;
    wire [7:0]  pix_out, w_out;
    wire        v_out;
    wire [23:0] drain_out;

    integer errors = 0;

    pe dut (
        .clk(clk), .rst_n(rst_n),
        .stall(stall), .clear_acc(clear_acc), .drain_en(drain_en),
        .pix_in(pix_in), .pix_out(pix_out),
        .w_in(w_in), .v_in(v_in), .w_out(w_out), .v_out(v_out),
        .drain_in(drain_in), .drain_out(drain_out)
    );

    always #5 clk = ~clk;   // 10ns clock period

    task check;
        input [23:0] exp_acc;
        input [8*32-1:0] label;
        begin
            if (drain_out !== exp_acc) begin
                $display("FAIL [%0s]: got %0d, expected %0d", label, drain_out, exp_acc);
                errors = errors + 1;
            end
        end
    endtask

    initial begin
        // 1. Async reset check
        #1 rst_n = 0;
        #3;
        if (drain_out !== 24'd0 || pix_out !== 8'd0 || w_out !== 8'd0 || v_out !== 1'b0) begin
            $display("FAIL [reset]: outputs not 0 during rst_n=0");
            errors = errors + 1;
        end
        @(negedge clk); rst_n = 1;

        // 2. Handout Fig. 1 MAC: 1*1 + 2*2 + 4*0 + 1*1 = 6
        @(negedge clk); v_in = 1; pix_in = 8'd1; w_in = 8'd1;
        @(posedge clk); #1; check(24'd1, "MAC step 1");
        if (pix_out !== 8'd1 || w_out !== 8'd1 || v_out !== 1'b1) begin
            $display("FAIL [forward]: 1-hop registers did not capture inputs");
            errors = errors + 1;
        end
        @(negedge clk); pix_in = 8'd2; w_in = 8'd2;
        @(posedge clk); #1; check(24'd5, "MAC step 2");
        @(negedge clk); pix_in = 8'd4; w_in = 8'd0;
        @(posedge clk); #1; check(24'd5, "MAC step 3");
        @(negedge clk); pix_in = 8'd1; w_in = 8'd1;
        @(posedge clk); #1; check(24'd6, "MAC step 4");

        // 3. Hold when v_in == 0
        @(negedge clk); v_in = 0; pix_in = 8'd99; w_in = 8'd99;
        @(posedge clk); #1; check(24'd6, "hold v_in=0");

        // 4. Clear + max-value K=16 test (256 * 255 * 255 = 16,646,400)
        @(negedge clk); clear_acc = 1;
        @(posedge clk); #1; check(24'd0, "clear_acc");
        @(negedge clk); clear_acc = 0; v_in = 1; pix_in = 8'd255; w_in = 8'd255;
        repeat (256) @(posedge clk);
        #1; check(24'd16646400, "max K=16 acc");

        // 5. Drain shift + stall freeze check
        @(negedge clk); v_in = 0; drain_en = 1; drain_in = 24'd99;
        @(posedge clk); #1; check(24'd99, "drain load 99");
        @(negedge clk); stall = 1; drain_in = 24'd77;
        @(posedge clk); #1; check(24'd99, "stall freeze");
        @(negedge clk); stall = 0;
        @(posedge clk); #1; check(24'd77, "drain resume 77");

        if (errors == 0) $display("ALL_PE_TESTS_PASS (6/6 checks clean)");
        else             $display("PE_TESTS_FAILED (%0d errors)", errors);
        $finish;
    end
endmodule
