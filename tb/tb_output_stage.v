module tb_output_stage;
    reg         clk = 0, rst_n = 1, stall = 0, in_valid = 0;
    reg  [23:0] acc_in = 0;
    reg  [7:0]  cfg_scale = 0;
    reg  [4:0]  cfg_shift = 0;
    wire        out_valid;
    wire [7:0]  pixel_out;
    integer     errors = 0;

    output_stage dut (
        .clk(clk), .rst_n(rst_n), .stall(stall),
        .in_valid(in_valid), .acc_in(acc_in),
        .cfg_scale(cfg_scale), .cfg_shift(cfg_shift),
        .out_valid(out_valid), .pixel_out(pixel_out)
    );

    always #5 clk = ~clk;

    task run_vec;
        input [23:0] acc;
        input [7:0]  m;
        input [4:0]  s;
        input [7:0]  exp;
        input [8*24-1:0] name;
        begin
            @(negedge clk);
            in_valid = 1'b1; acc_in = acc; cfg_scale = m; cfg_shift = s;
            @(posedge clk); // S1 latches
            @(negedge clk); in_valid = 1'b0;
            @(posedge clk); #1; // S2 latches
            if (out_valid !== 1'b1 || pixel_out !== exp) begin
                $display("FAIL [%0s]: got v=%b px=%0d, exp v=1 px=%0d", name, out_valid, pixel_out, exp);
                errors = errors + 1;
            end
        end
    endtask

    initial begin
        #1 rst_n = 0;
        #3;
        if (out_valid !== 1'b0 || pixel_out !== 8'd0) errors = errors + 1;
        @(negedge clk); rst_n = 1'b1;

        run_vec(24'd1000,     8'd77,  5'd9,  8'd150, "handout_ex1");
        run_vec(24'd6,        8'd3,   5'd2,  8'd5,   "exact_half_up");
        run_vec(24'd4000,     8'd77,  5'd9,  8'd255, "saturate_255");
        run_vec(24'd0,        8'd255, 5'd0,  8'd0,   "zero_acc");
        run_vec(24'd254,      8'd1,   5'd0,  8'd254, "s0_no_clamp");
        run_vec(24'd300,      8'd1,   5'd0,  8'd255, "s0_clamp");
        run_vec(24'd16646400, 8'd255, 5'd31, 8'd2,   "33bit_overflow");
        run_vec(24'd1,        8'd1,   5'd1,  8'd1,   "half_0.5_to_1");

        // Back-pressure stall freeze test
        @(negedge clk); in_valid = 1'b1; acc_in = 24'd1000; cfg_scale = 8'd77; cfg_shift = 5'd9;
        @(posedge clk);
        @(negedge clk); in_valid = 1'b1; acc_in = 24'd6;    cfg_scale = 8'd3;  cfg_shift = 5'd2;
        @(posedge clk); #1;
        if (pixel_out !== 8'd150) errors = errors + 1;
        @(negedge clk); stall = 1'b1; in_valid = 1'b0;
        @(posedge clk); #1;
        if (out_valid !== 1'b1 || pixel_out !== 8'd150) begin
            $display("FAIL [stall_freeze]: output changed while stall=1");
            errors = errors + 1;
        end
        @(negedge clk); stall = 1'b0;
        @(posedge clk); #1;
        if (out_valid !== 1'b1 || pixel_out !== 8'd5) begin
            $display("FAIL [stall_resume]: got %0d, exp 5", pixel_out);
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL_OUTPUT_STAGE_TESTS_PASS (9/9 checks clean)");
        else             $display("OUTPUT_STAGE_TESTS_FAILED (%0d errors)", errors);
        $finish;
    end
endmodule
