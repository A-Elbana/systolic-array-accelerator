// tb_systolic_array.v - unit test of the 8 x 8 weight-stationary array (rtl/systolic_array.v)
//
//   iverilog -g2005 -o sa.vvp tb/tb_systolic_array.v rtl/systolic_array.v rtl/pe.v && vvp -n sa.vvp
//
// The bench drives the array as the controller does and checks every sum that leaves
// chain position 63 against a model that does not copy the RTL's shift registers. It
// works on the history of the inputs instead, counting only cycles without stall:
//   - PE(r,c) sits at chain position k = 8r + 7 - c (even rows) or 8r + c (odd rows),
//     and its distance from the row's feeding edge is d = 8r + 7 - k in both cases;
//   - a sum that enters at step e meets position k at step e + k, where that PE sees the
//     pixel fed into its row at step e + k - d;
//   - the token entering at step T switches position k to its shadow weight from step
//     T + k + 1 on.
// So sum_out after step E = sum_in(E - 63) + sum over k of feed_r(E - 63 + k - d_k) * w_k.
// Two weight sets are loaded through the shadow chain (8 shifts, top row last), the second
// while the array computes with the first; a token switches each one in. Stalls are random;
// during a stall sum_out must hold. Prints SYSTOLIC_ARRAY_TESTS_PASSED or _FAILED.
`timescale 1ns/1ps
module tb_systolic_array;
    reg         clk = 0, rst_n = 0;
    reg         stall = 0, sh_shift = 0, tok_in = 0;
    reg  [63:0] sh_top = 0, feed = 0;
    reg  [23:0] sum_in = 0;
    wire [23:0] sum_out;

    systolic_array dut (.clk(clk), .rst_n(rst_n), .stall(stall), .sh_shift(sh_shift),
        .sh_top(sh_top), .tok_in(tok_in), .sum_in(sum_in), .feed(feed), .sum_out(sum_out));

    always #5 clk = ~clk;

    localparam H = 4096;                      // steps recorded
    reg  [63:0] fh  [0:H-1];                  // feed at step e
    reg  [23:0] sh  [0:H-1];                  // sum_in at step e
    reg  [7:0]  W1  [0:63], W2 [0:63];        // weight sets, index 8r + c
    integer     T1 = 1000000, T2 = 1000000;   // steps at which the tokens entered (none yet)
    integer     L = 0;                        // steps (rising edges without stall)
    integer     errors = 0, checks = 0, holds = 0, seed = 3, i, r, c, k, d;
    reg  [23:0] exp_sum, last_out;
    reg  [31:0] rnd;
    reg         stall_q;

    // Active weight of chain position k at step e
    function [7:0] wk(input integer kk, input integer e);
        integer rr, cc;
        begin
            rr = kk / 8;
            cc = (rr % 2 == 0) ? 7 - (kk % 8) : kk % 8;
            if (e > T2 + kk)      wk = W2[8*rr + cc];
            else if (e > T1 + kk) wk = W1[8*rr + cc];
            else                  wk = 8'd0;
        end
    endfunction

    always @(posedge clk) if (rst_n) begin
        stall_q = stall;
        if (!stall) begin
            L = L + 1;
            fh[L] = feed;
            sh[L] = sum_in;
            if (tok_in) begin
                if (T1 == 1000000) T1 = L; else T2 = L;
            end
        end
        #1;
        if (stall_q) begin
            holds = holds + 1;
            if (sum_out !== last_out) begin
                errors = errors + 1;
                if (errors <= 10) $display("ERROR t=%0t: sum_out changed during a stall", $time);
            end
        end else if (L > 80) begin
            exp_sum = sh[L-63];
            for (k = 0; k < 64; k = k + 1) begin
                r = k / 8;
                d = 8*r + 7 - k;
                exp_sum = exp_sum + fh[L-63+k-d][8*r +: 8] * wk(k, L-63+k);
            end
            checks = checks + 1;
            if (sum_out !== exp_sum) begin
                errors = errors + 1;
                if (errors <= 10)
                    $display("ERROR step %0d: sum_out %0d, expected %0d", L, sum_out, exp_sum);
            end
        end
        last_out = sum_out;
    end

    // Shadow loading: 8 shifts, row 7 first, so the last row pushed ends in row 0
    task load(input integer set);
        integer rr, cc;
        begin
            for (rr = 7; rr >= 0; rr = rr - 1) begin
                @(negedge clk);
                sh_shift = 1;
                for (cc = 0; cc < 8; cc = cc + 1)
                    sh_top[8*cc +: 8] = (set == 1) ? W1[8*rr + cc] : W2[8*rr + cc];
            end
            @(negedge clk) sh_shift = 0;
        end
    endtask

    // Random pixels, sums and stalls; one token at the given step (-1 = none), never stalled
    task run(input integer cycles, input integer stall_pct, input integer tok_at);
        integer n;
        begin
            for (n = 0; n < cycles; n = n + 1) begin
                @(negedge clk);
                rnd    = $random(seed);
                stall  = (rnd % 100 < stall_pct) && (n != tok_at);
                feed   = {$random(seed), $random(seed)};
                sum_in = $random(seed) & 24'h3FFFFF;
                tok_in = (n == tok_at);
            end
            @(negedge clk) tok_in = 0;
        end
    endtask

    initial begin
        for (i = 0; i < 64; i = i + 1) begin
            W1[i] = $random(seed);
            W2[i] = $random(seed);
        end
        W1[0] = 8'd255; W2[63] = 8'd255;
        #32 rst_n = 1;
        load(1);                            // set 1 into the shadow chain
        run(200, 0, 100);                   // weights still 0, token at step 100 -> set 1
        fork
            load(2);                        // set 2 into the shadow chain while computing
            run(150, 15, -1);
        join
        run(1500, 15, 300);                 // token -> set 2, with stalls
        @(negedge clk) stall = 1;           // long stall
        repeat (40) @(negedge clk);
        run(600, 50, -1);
        @(posedge clk); #2;
        if (errors == 0 && checks > 1000 && T2 < 1000000)
            $display("SYSTOLIC_ARRAY_TESTS_PASSED (%0d sums checked, %0d stall cycles, tokens at steps %0d and %0d)",
                     checks, holds, T1, T2);
        else
            $display("SYSTOLIC_ARRAY_TESTS_FAILED (%0d errors, %0d sums checked)", errors, checks);
        $finish;
    end
endmodule
