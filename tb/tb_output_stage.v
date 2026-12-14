// tb_output_stage.v - Testbench for output_stage.v (Build Step 3)
//
// Rule under test: out = min(round(acc * M / 2^s), 255), exact halves round UP.
//
// Part A (directed): the handout's examples, saturation, the 33-bit rounding-overflow trap,
//                    and a stall freezing a full pipeline.
// Part B (corner sweep): every s = 0..31 x 8 values of M x boundary accs (0, 1, max legal sum
//                    16,646,400, 2^24-1, ...) plus values whose product lands exactly ON, just
//                    BELOW and just ABOVE a .5 rounding point, around outputs 0, 1, 5, 254, 255, 256.
// Part C (random):   200,000 random (acc, M, s).
// Parts B and C are streamed back to back through the 2-stage pipeline, with random input
// gaps (in_valid = 0) and random stall cycles; outputs are checked in order.
//
// The expected value comes from ref_out(), which uses quotient + remainder (a different method
// from the RTL's add-bias-then-shift), with 64-bit arithmetic so it cannot overflow.
// It was cross-checked against model/gold.py::rescale on the same vector set.
//
// Run:  iverilog -g2005 -Wall -o sim_os tb/tb_output_stage.v rtl/output_stage.v && vvp -n sim_os
module tb_output_stage;
    reg         clk = 0, rst_n = 1, stall = 0, in_valid = 0;
    reg  [23:0] acc_in = 0;
    reg  [7:0]  cfg_scale = 0;
    reg  [4:0]  cfg_shift = 0;
    wire        out_valid;
    wire [7:0]  pixel_out;
    integer     errors = 0, checks = 0;
    integer     seed = 32'h05_0003;

    output_stage dut (
        .clk(clk), .rst_n(rst_n), .stall(stall),
        .in_valid(in_valid), .acc_in(acc_in),
        .cfg_scale(cfg_scale), .cfg_shift(cfg_shift),
        .out_valid(out_valid), .pixel_out(pixel_out)
    );

    always #5 clk = ~clk;

    // ---------------- reference model ----------------
    function [7:0] ref_out;
        input [23:0] acc;
        input [7:0]  m;
        input [4:0]  s;
        reg [63:0] p, q, r;
        begin
            p = {40'd0, acc} * {56'd0, m};
            q = p >> s;                      // integer part
            r = p - (q << s);                // remainder, 0 .. 2^s - 1
            if (s != 0 && (r << 1) >= (64'd1 << s))
                q = q + 64'd1;               // fraction >= 0.5 -> round up
            ref_out = (q > 64'd255) ? 8'd255 : q[7:0];
        end
    endfunction

    // ---------------- Part A: directed ----------------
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
            checks = checks + 1;
            if (out_valid !== 1'b1 || pixel_out !== exp || ref_out(acc, m, s) !== exp) begin
                $display("FAIL [%0s]: got v=%b px=%0d, exp v=1 px=%0d (model %0d)",
                         name, out_valid, pixel_out, exp, ref_out(acc, m, s));
                errors = errors + 1;
            end
        end
    endtask

    // ---------------- Parts B/C: vector list + streaming ----------------
    localparam MAXV = 220000;
    reg [23:0] va [0:MAXV-1];
    reg [7:0]  vm [0:MAXV-1];
    reg [4:0]  vs [0:MAXV-1];
    integer    nv = 0;

    task add_vec;
        input [63:0] acc;
        input [7:0]  m;
        input [4:0]  s;
        begin
            if (acc < 64'd16777216 && nv < MAXV) begin
                va[nv] = acc[23:0]; vm[nv] = m; vs[nv] = s; nv = nv + 1;
            end
        end
    endtask

    task build_corner_vectors;
        integer s, mi, ai, qi, d;
        reg [7:0]  m;
        reg [63:0] tgt;
        reg [63:0] accs [0:8];
        reg [7:0]  ms   [0:7];
        integer    qs   [0:5];
        begin
            ms[0] = 1; ms[1] = 2; ms[2] = 3; ms[3] = 77; ms[4] = 127; ms[5] = 128; ms[6] = 254; ms[7] = 255;
            qs[0] = 0; qs[1] = 1; qs[2] = 5; qs[3] = 254; qs[4] = 255; qs[5] = 256;
            accs[0] = 0; accs[1] = 1; accs[2] = 2; accs[3] = 3; accs[4] = 255; accs[5] = 256;
            accs[6] = 16646400; accs[7] = 16646399; accs[8] = 16777215;
            for (s = 0; s < 32; s = s + 1)
                for (mi = 0; mi < 8; mi = mi + 1) begin
                    m = ms[mi];
                    for (ai = 0; ai < 9; ai = ai + 1) add_vec(accs[ai], m, s);
                    add_vec({$random(seed)} % 16646401, m, s);
                    if (s >= 1)
                        for (qi = 0; qi < 6; qi = qi + 1)
                            for (d = -1; d <= 1; d = d + 1) begin
                                // product = q + 0.5 (+d/2^s): acc = floor(tgt/M) and floor+1
                                tgt = (qs[qi] << s) + (64'd1 << (s - 1)) + d;
                                add_vec(tgt / m, m, s);
                                add_vec(tgt / m + 1, m, s);
                            end
                end
        end
    endtask

    integer sent, got, i;
    reg     streaming = 1'b0;

    // Driver: changes inputs on the falling edge. An item offered on a stalled edge is
    // offered again (the stage did not take it).
    always @(negedge clk) if (streaming) begin
        if (!stall || !in_valid) begin              // previous offer (if any) was taken
            if (sent < nv && (($random(seed) & 7) != 0)) begin
                in_valid <= 1'b1; acc_in <= va[sent]; cfg_scale <= vm[sent]; cfg_shift <= vs[sent];
                sent <= sent + 1;
            end else
                in_valid <= 1'b0;                   // random gap
        end
        stall <= (($random(seed) & 3) == 0);        // 1/4 of edges stalled
    end

    // Monitor: on every non-stalled edge, a valid output leaves stage 2
    always @(posedge clk) if (streaming && out_valid && !stall) begin
        checks = checks + 1;
        if (pixel_out !== ref_out(va[got], vm[got], vs[got])) begin
            errors = errors + 1;
            if (errors < 10)
                $display("FAIL [vector %0d] acc=%0d M=%0d s=%0d: got %0d, exp %0d",
                         got, va[got], vm[got], vs[got], pixel_out, ref_out(va[got], vm[got], vs[got]));
        end
        got = got + 1;
    end

    initial begin
        // reset: outputs 0
        #1 rst_n = 0;
        #3;
        checks = checks + 1;
        if (out_valid !== 1'b0 || pixel_out !== 8'd0) begin
            $display("FAIL [reset]: outputs not 0 during reset");
            errors = errors + 1;
        end
        @(negedge clk); rst_n = 1'b1;

        // ===== Part A =====
        run_vec(24'd1000,     8'd77,  5'd9,  8'd150, "handout_ex1");
        run_vec(24'd6,        8'd3,   5'd2,  8'd5,   "exact_half_up");
        run_vec(24'd4000,     8'd77,  5'd9,  8'd255, "saturate_255");
        run_vec(24'd0,        8'd255, 5'd0,  8'd0,   "zero_acc");
        run_vec(24'd254,      8'd1,   5'd0,  8'd254, "s0_no_clamp");
        run_vec(24'd300,      8'd1,   5'd0,  8'd255, "s0_clamp");
        run_vec(24'd16646400, 8'd255, 5'd31, 8'd2,   "33bit_overflow");
        run_vec(24'd1,        8'd1,   5'd1,  8'd1,   "half_0.5_to_1");
        run_vec(24'd1,        8'd1,   5'd2,  8'd0,   "quarter_down");
        run_vec(24'd3,        8'd1,   5'd2,  8'd1,   "0.75_up");
        run_vec(24'd16646400, 8'd1,   5'd31, 8'd0,   "tiny_scale");

        // Back-pressure stall freeze test (two items in flight)
        @(negedge clk); in_valid = 1'b1; acc_in = 24'd1000; cfg_scale = 8'd77; cfg_shift = 5'd9;
        @(posedge clk);
        @(negedge clk); in_valid = 1'b1; acc_in = 24'd6;    cfg_scale = 8'd3;  cfg_shift = 5'd2;
        @(posedge clk); #1;
        checks = checks + 1;
        if (pixel_out !== 8'd150) begin
            $display("FAIL [pipeline]: got %0d, exp 150", pixel_out);
            errors = errors + 1;
        end
        @(negedge clk); stall = 1'b1; in_valid = 1'b0;
        @(posedge clk); #1;
        checks = checks + 1;
        if (out_valid !== 1'b1 || pixel_out !== 8'd150) begin
            $display("FAIL [stall_freeze]: output changed while stall=1");
            errors = errors + 1;
        end
        @(negedge clk); stall = 1'b0;
        @(posedge clk); #1;
        checks = checks + 1;
        if (out_valid !== 1'b1 || pixel_out !== 8'd5) begin
            $display("FAIL [stall_resume]: got %0d, exp 5", pixel_out);
            errors = errors + 1;
        end
        @(posedge clk); #1;
        checks = checks + 1;
        if (out_valid !== 1'b0) begin
            $display("FAIL [drain]: out_valid still 1 with nothing in flight");
            errors = errors + 1;
        end
        $display("Part A done (%0d checks)", checks);

        // ===== Parts B + C =====
        build_corner_vectors;
        $display("Part B: %0d corner vectors", nv);
        for (i = 0; i < 200000; i = i + 1)
            add_vec({$random(seed)} % 16646401, 1 + {$random(seed)} % 255, $random(seed));
        $display("Part C: %0d vectors in total", nv);
        @(negedge clk);
        in_valid = 1'b0; stall = 1'b0; sent = 0; got = 0;
        streaming = 1'b1;
        wait (got == nv);
        streaming = 1'b0;

        if (errors == 0) $display("ALL_OUTPUT_STAGE_TESTS_PASS (%0d checks clean)", checks);
        else             $display("OUTPUT_STAGE_TESTS_FAILED (%0d errors in %0d checks)", errors, checks);
        $finish;
    end
endmodule
