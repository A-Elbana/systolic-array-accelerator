// tb_pe.v - Testbench for pe.v (Build Step 1)
//
// Part A (directed): reset, the handout's Fig. 1 MAC, hold, clear, the K=16 maximum sum,
//                    drain, stall, and the priority rules between clear / drain / MAC / stall.
// Part B (random):   20,000 cycles of random stall/clear/drain/valid/data, compared every cycle
//                    against a reference model of the PE written from its specification:
//                      - stall = 1      : nothing changes
//                      - otherwise      : pix/w/v are forwarded (1-hop registers), and
//                                         acc <= clear ? 0 : drain ? drain_in : v ? acc + pix*w : acc
//
// Run:  iverilog -g2005 -Wall -o sim_pe tb/tb_pe.v rtl/pe.v && vvp -n sim_pe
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
    integer checks = 0;

    pe dut (
        .clk(clk), .rst_n(rst_n),
        .stall(stall), .clear_acc(clear_acc), .drain_en(drain_en),
        .pix_in(pix_in), .pix_out(pix_out),
        .w_in(w_in), .v_in(v_in), .w_out(w_out), .v_out(v_out),
        .drain_in(drain_in), .drain_out(drain_out)
    );

    always #5 clk = ~clk;   // 10 ns clock period

    // Checks the accumulator (drain_out is a direct tap of acc)
    task check;
        input [23:0] exp_acc;
        input [8*32-1:0] label;
        begin
            checks = checks + 1;
            if (drain_out !== exp_acc) begin
                $display("FAIL [%0s]: acc got %0d, expected %0d", label, drain_out, exp_acc);
                errors = errors + 1;
            end
        end
    endtask

    // Checks the three forwarding registers
    task check_fwd;
        input [7:0] exp_pix;
        input [7:0] exp_w;
        input       exp_v;
        input [8*32-1:0] label;
        begin
            checks = checks + 1;
            if (pix_out !== exp_pix || w_out !== exp_w || v_out !== exp_v) begin
                $display("FAIL [%0s]: pix/w/v got %0d/%0d/%b, expected %0d/%0d/%b",
                         label, pix_out, w_out, v_out, exp_pix, exp_w, exp_v);
                errors = errors + 1;
            end
        end
    endtask

    // ---------------- Part B: random test against a reference model ----------------
    reg  [23:0] m_acc;
    reg  [7:0]  m_pix, m_w;
    reg         m_v;
    integer     seed = 32'h0E_0001;
    integer     cyc;

    task random_test;
        input integer ncycles;
        begin
            // Start from a known state: clear the accumulator (not stalled)
            @(negedge clk);
            stall = 0; clear_acc = 1; drain_en = 0; v_in = 0;
            pix_in = 0; w_in = 0; drain_in = 0;
            @(posedge clk); #1;
            m_acc = 24'd0; m_pix = 8'd0; m_w = 8'd0; m_v = 1'b0;
            for (cyc = 0; cyc < ncycles; cyc = cyc + 1) begin
                @(negedge clk);
                stall     = (($random(seed) & 7) == 0);        // 1/8 of cycles stalled
                clear_acc = (($random(seed) & 31) == 0);       // rare clears
                drain_en  = (($random(seed) & 15) == 0);       // occasional drain loads
                v_in      = (($random(seed) & 3) != 0);        // valid 3/4 of the time
                pix_in    = (($random(seed) & 15) == 0) ? 8'hFF : $random(seed);
                w_in      = (($random(seed) & 15) == 0) ? 8'hFF : $random(seed);
                drain_in  = $random(seed);
                // Reference model update (what the edge must do)
                if (!stall) begin
                    if (clear_acc)      m_acc = 24'd0;
                    else if (drain_en)  m_acc = drain_in;
                    else if (v_in)      m_acc = m_acc + pix_in * w_in;
                    m_pix = pix_in; m_w = w_in; m_v = v_in;
                end
                @(posedge clk); #1;
                checks = checks + 1;
                if (drain_out !== m_acc || pix_out !== m_pix || w_out !== m_w || v_out !== m_v) begin
                    errors = errors + 1;
                    if (errors < 10)
                        $display("FAIL [random cycle %0d]: acc %0d (exp %0d) pix %0d (exp %0d) w %0d (exp %0d) v %b (exp %b)",
                                 cyc, drain_out, m_acc, pix_out, m_pix, w_out, m_w, v_out, m_v);
                end
            end
        end
    endtask

    initial begin
        // ================= Part A: directed tests =================
        // 1. Async reset: outputs are 0 while rst_n = 0 (no clock edge needed)
        #1 rst_n = 0;
        #3;
        checks = checks + 1;
        if (drain_out !== 24'd0 || pix_out !== 8'd0 || w_out !== 8'd0 || v_out !== 1'b0) begin
            $display("FAIL [reset]: outputs not 0 during rst_n=0");
            errors = errors + 1;
        end
        @(negedge clk); rst_n = 1;

        // 2. Handout Fig. 1 MAC: 1*1 + 2*2 + 4*0 + 1*1 = 6
        @(negedge clk); v_in = 1; pix_in = 8'd1; w_in = 8'd1;
        @(posedge clk); #1; check(24'd1, "MAC step 1");
        check_fwd(8'd1, 8'd1, 1'b1, "forward step 1");
        @(negedge clk); pix_in = 8'd2; w_in = 8'd2;
        @(posedge clk); #1; check(24'd5, "MAC step 2");
        @(negedge clk); pix_in = 8'd4; w_in = 8'd0;
        @(posedge clk); #1; check(24'd5, "MAC step 3");
        @(negedge clk); pix_in = 8'd1; w_in = 8'd1;
        @(posedge clk); #1; check(24'd6, "MAC step 4");

        // 3. Hold when v_in == 0 (data still forwarded)
        @(negedge clk); v_in = 0; pix_in = 8'd99; w_in = 8'd98;
        @(posedge clk); #1; check(24'd6, "hold v_in=0");
        check_fwd(8'd99, 8'd98, 1'b0, "forward while v_in=0");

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

        // 6. clear_acc has priority over a valid MAC
        @(negedge clk); drain_en = 0; v_in = 1; pix_in = 8'd10; w_in = 8'd10; clear_acc = 1;
        @(posedge clk); #1; check(24'd0, "clear beats MAC");

        // 7. drain_en has priority over a valid MAC
        @(negedge clk); clear_acc = 0; drain_en = 1; drain_in = 24'd1234; v_in = 1;
        @(posedge clk); #1; check(24'd1234, "drain beats MAC");

        // 8. stall has priority over clear_acc: a clear issued while stalled is LOST
        //    (contract for the controller: never clear during a stall)
        @(negedge clk); drain_en = 0; v_in = 0; stall = 1; clear_acc = 1;
        @(posedge clk); #1; check(24'd1234, "clear ignored during stall");
        @(negedge clk); stall = 0; clear_acc = 0;

        // 9. stall freezes a MAC in progress and the forwarding registers
        @(negedge clk); v_in = 1; pix_in = 8'd2; w_in = 8'd3;           // 1234 + 6 = 1240
        @(posedge clk); #1; check(24'd1240, "MAC before stall");
        check_fwd(8'd2, 8'd3, 1'b1, "forward before stall");
        @(negedge clk); stall = 1; pix_in = 8'd50; w_in = 8'd50; v_in = 0;
        @(posedge clk); #1; check(24'd1240, "acc frozen in stall");
        check_fwd(8'd2, 8'd3, 1'b1, "forward frozen in stall");
        @(negedge clk); stall = 0; v_in = 1; pix_in = 8'd1; w_in = 8'd1;
        @(posedge clk); #1; check(24'd1241, "MAC resumes after stall");

        // 10. The 24-bit accumulator wraps (never happens for legal jobs: max is 16,646,400)
        @(negedge clk); v_in = 0; drain_en = 1; drain_in = 24'hFFFFFF;
        @(posedge clk); #1;
        @(negedge clk); drain_en = 0; v_in = 1; pix_in = 8'd1; w_in = 8'd2;
        @(posedge clk); #1; check(24'd1, "24-bit wrap");
        @(negedge clk); v_in = 0;

        // ================= Part B: random test =================
        random_test(20000);

        if (errors == 0) $display("ALL_PE_TESTS_PASS (%0d checks clean)", checks);
        else             $display("PE_TESTS_FAILED (%0d errors in %0d checks)", errors, checks);
        $finish;
    end
endmodule
