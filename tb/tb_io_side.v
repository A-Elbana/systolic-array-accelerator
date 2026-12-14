`timescale 1ns / 1ps
// tb_io_side.v - Testbench for out_packer.v + skid_buffer.v (Build Step 4)
//
// Chain under test: pixels -> out_packer (4 pixels -> 1 word, LSB first) -> skid_buffer -> out_*.
// A monitor checks on every rising edge that a stalled word (out_valid && !out_ready) is neither
// withdrawn nor changed, that every transferred word matches the expected packing, that no extra
// words appear, and that handshake signals are never X.
//
//   (a)    full-rate streaming with no bubbles
//   (b)    partial last words of 1, 2, 3 bytes (unused bytes must be 0); a 1-pixel job
//   (c)    random out_ready stalls (50 %) and 8-cycle stall bursts
//   (d)    back-to-back jobs without reset, with and without job_clear
//   (e)    300 random jobs: random pixels, random length 1..300, random GAPS on the pixel input
//          (pix_valid = 0, with junk on pix_data/pix_last), random job_clear, and out_ready
//          stalls of 1..50 cycles at 0 / 25 / 50 / 75 / 90 % probability
//   (f)    the very last word of a job held by a 60-cycle out_ready stall
//
// Run:  iverilog -g2005 -Wall -s tb_io_side -o sim_io rtl/skid_buffer.v rtl/out_packer.v tb/tb_io_side.v
//       vvp -n sim_io            (add +vcd to write tb_io_side.vcd)

module tb_io_side;

    // Clock & Reset
    reg         clk;
    reg         rst_n;
    reg         job_clear;

    // Upstream pixel stimulus -> out_packer
    reg         pix_valid;
    wire        pix_ready;
    reg  [7:0]  pix_data;
    reg         pix_last;

    // Interconnect: out_packer <-> skid_buffer
    wire        s_valid;
    wire        s_ready;
    wire [31:0] s_data;

    // Downstream external output <- skid_buffer
    wire        out_valid;
    reg         out_ready;
    wire [31:0] out_data;

    // DUT 1: 4-to-1 Byte Packer
    out_packer u_packer (
        .clk       (clk),
        .rst_n     (rst_n),
        .job_clear (job_clear),
        .pix_valid (pix_valid),
        .pix_ready (pix_ready),
        .pix_data  (pix_data),
        .pix_last  (pix_last),
        .s_ready   (s_ready),
        .s_valid   (s_valid),
        .s_data    (s_data)
    );

    // DUT 2: 1-Deep Output Skid Buffer
    skid_buffer #(.WIDTH(32)) u_skid (
        .clk       (clk),
        .rst_n     (rst_n),
        .s_valid   (s_valid),
        .s_ready   (s_ready),
        .s_data    (s_data),
        .m_valid   (out_valid),
        .m_ready   (out_ready),
        .m_data    (out_data)
    );

    // 100 MHz clock (10 ns period)
    initial clk = 1'b0;
    always #5 clk = ~clk;

    // Scoreboard & Protocol Checker State
    reg [7:0]  src_bytes    [0:1023];
    reg [31:0] exp_words    [0:255];
    integer    num_exp_words;
    integer    rx_word_idx;
    integer    err_cnt;

    // Stall mode control for receiver process:
    // 0 = always ready (full rate), 1 = 50% random stalls, 2 = 8-cycle bursts + random stalls,
    // 3 = with probability stall_pct % per cycle, out_ready low for 1..50 cycles,
    // 4 = out_ready low while hold_last is 1 (directed stall on the last word)
    integer    stall_mode;
    integer    stall_pct;
    reg        hold_last;
    integer    words_checked;
    integer    burst_cnt;
    integer    seed;

    // Track AXI-Stream stability across stalled cycles
    reg        prev_stalled;
    reg [31:0] prev_out_data;

    // =========================================================================
    // Continuous AXI-Stream Handshake & Data Scoreboard Monitor
    // =========================================================================
    always @(posedge clk) begin
        if (!rst_n) begin
            prev_stalled  <= 1'b0;
            prev_out_data <= 32'd0;
        end else begin
            // 1. Check AXI-Stream persistence rule: once valid && !ready, valid must
            //    stay 1 and data must remain unchanged on the next cycle.
            if (prev_stalled) begin
                if (!out_valid) begin
                    $display("FAIL [Time %0t]: AXI-Stream violation! out_valid dropped during stall.", $time);
                    err_cnt = err_cnt + 1;
                end
                if (out_data !== prev_out_data) begin
                    $display("FAIL [Time %0t]: AXI-Stream violation! out_data changed during stall (was 0x%08h, now 0x%08h).",
                             $time, prev_out_data, out_data);
                    err_cnt = err_cnt + 1;
                end
            end

            // 0. Handshake signals must never be X/Z after reset
            if (out_valid === 1'bx || out_valid === 1'bz || pix_ready === 1'bx || s_ready === 1'bx) begin
                $display("FAIL [Time %0t]: X/Z on a handshake signal (out_valid=%b pix_ready=%b s_ready=%b)",
                         $time, out_valid, pix_ready, s_ready);
                err_cnt = err_cnt + 1;
            end

            prev_stalled <= (out_valid && !out_ready);
            if (out_valid)
                prev_out_data <= out_data;

            // 2. Capture and verify transferred 32-bit words
            if (out_valid && out_ready) begin
                if (rx_word_idx >= num_exp_words) begin
                    $display("FAIL [Time %0t]: Extra unexpected word 0x%08h received (expected %0d words).",
                             $time, out_data, num_exp_words);
                    err_cnt = err_cnt + 1;
                end else begin
                    if (out_data !== exp_words[rx_word_idx]) begin
                        $display("FAIL [Time %0t]: Word %0d mismatch! Expected 0x%08h, Got 0x%08h.",
                                 $time, rx_word_idx, exp_words[rx_word_idx], out_data);
                        err_cnt = err_cnt + 1;
                    end
                    rx_word_idx = rx_word_idx + 1;
                    words_checked = words_checked + 1;
                end
            end
        end
    end

    // =========================================================================
    // Downstream Receiver (out_ready Driver)
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_ready <= 1'b0;
            burst_cnt <= 0;
        end else begin
            case (stall_mode)
                0: begin
                    // Full-rate zero-bubble acceptance
                    out_ready <= 1'b1;
                end
                1: begin
                    // ~50% random out_ready stalls
                    out_ready <= ({$random(seed)} % 2) == 0;
                end
                2: begin
                    // Heavy back-pressure: 8-cycle stall bursts + 50% random stalls
                    if (burst_cnt > 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= burst_cnt - 1;
                    end else if (({$random(seed)} % 8) == 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= 7; // Total 8 stalled cycles including this one
                    end else begin
                        out_ready <= ({$random(seed)} % 2) == 0;
                    end
                end
                3: begin
                    // Long random stalls: 1..50 cycles, started with probability stall_pct %
                    if (burst_cnt > 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= burst_cnt - 1;
                    end else if (({$random(seed)} % 100) < stall_pct) begin
                        out_ready <= 1'b0;
                        burst_cnt <= {$random(seed)} % 50;
                    end else begin
                        out_ready <= 1'b1;
                    end
                end
                4: begin
                    out_ready <= !hold_last;
                end
                default: out_ready <= 1'b1;
            endcase
        end
    end

    // =========================================================================
    // Helper Task: Build Golden Expected Words (LSB-First + Zero Padding)
    // =========================================================================
    task build_expected_words;
        input integer num_bytes;
        input [7:0]   base_val;
        integer i, w_idx, b_lane;
        reg [31:0] w_tmp;
        begin
            num_exp_words = (num_bytes + 3) / 4;
            for (i = 0; i < num_bytes; i = i + 1) begin
                src_bytes[i] = base_val + i[7:0];
            end
            for (w_idx = 0; w_idx < num_exp_words; w_idx = w_idx + 1) begin
                w_tmp = 32'd0;
                for (b_lane = 0; b_lane < 4; b_lane = b_lane + 1) begin
                    if ((w_idx * 4 + b_lane) < num_bytes) begin
                        w_tmp[b_lane*8 +: 8] = src_bytes[w_idx * 4 + b_lane];
                    end
                end
                exp_words[w_idx] = w_tmp;
            end
        end
    endtask

    // =========================================================================
    // Helper Task: Drive a Complete Pixel Stream Job & Wait for Drain
    // =========================================================================
    task run_job;
        input integer num_bytes;
        input [7:0]   base_val;
        input integer mode;
        input integer assert_job_clear;
        input integer check_zero_bubble;
        integer p_idx;
        integer total_cycles;
        integer watchdog;
        begin
            build_expected_words(num_bytes, base_val);
            rx_word_idx  = 0;
            stall_mode   = mode;
            prev_stalled = 1'b0;

            // Optional 1-cycle synchronous job_clear pulse (without touching rst_n)
            if (assert_job_clear) begin
                @(negedge clk);
                job_clear = 1'b1;
                @(posedge clk);
                #1;
                job_clear = 1'b0;
            end

            // Stream all num_bytes pixels into out_packer and count total cycles
            p_idx        = 0;
            total_cycles = 0;
            while (p_idx < num_bytes) begin
                @(negedge clk);
                pix_valid = 1'b1;
                pix_data  = src_bytes[p_idx];
                pix_last  = (p_idx == (num_bytes - 1)) ? 1'b1 : 1'b0;
                @(posedge clk);
                total_cycles = total_cycles + 1;
                if (pix_valid && pix_ready) begin
                    p_idx = p_idx + 1;
                end
            end

            // Deassert upstream pix_valid immediately after final pixel transfers
            @(negedge clk);
            pix_valid = 1'b0;
            pix_data  = 8'd0;
            pix_last  = 1'b0;

            // Wait for remaining 32-bit word(s) to exit skid_buffer
            watchdog = 0;
            while (rx_word_idx < num_exp_words && watchdog < 100000) begin
                @(posedge clk);
                total_cycles = total_cycles + 1;
                watchdog     = watchdog + 1;
            end

            if (watchdog >= 100000) begin
                $display("FAIL: Watchdog timeout! Received %0d / %0d words.", rx_word_idx, num_exp_words);
                err_cnt = err_cnt + 1;
            end

            // At 1 pixel/cycle + 1-cycle skid_buffer + 1-cycle handshake latency, zero-bubble streaming
            // finishes all num_bytes in exactly (num_bytes + 2) clock cycles.
            if (check_zero_bubble && (total_cycles != (num_bytes + 2))) begin
                $display("FAIL: Bubble detected in full-rate streaming! total_cycles=%0d, expected=%0d",
                         total_cycles, num_bytes + 2);
                err_cnt = err_cnt + 1;
            end

            // Allow 2 idle cycles to confirm no spurious trailing words appear
            repeat (2) @(posedge clk);
        end
    endtask

    // =========================================================================
    // Helper Task: random job with input gaps (tests (e) and (f))
    // =========================================================================
    task run_random_job;
        input integer num_bytes;
        input integer gap_pct;           // % of pixels preceded by a gap of 1..4 cycles
        input integer assert_job_clear;
        integer i, w_idx, b_lane, p_idx, gap, watchdog;
        reg [31:0] w_tmp;
        begin
            // random source bytes and expected words
            num_exp_words = (num_bytes + 3) / 4;
            for (i = 0; i < num_bytes; i = i + 1) src_bytes[i] = $random(seed);
            for (w_idx = 0; w_idx < num_exp_words; w_idx = w_idx + 1) begin
                w_tmp = 32'd0;
                for (b_lane = 0; b_lane < 4; b_lane = b_lane + 1)
                    if ((w_idx * 4 + b_lane) < num_bytes)
                        w_tmp[b_lane*8 +: 8] = src_bytes[w_idx * 4 + b_lane];
                exp_words[w_idx] = w_tmp;
            end
            rx_word_idx = 0;

            if (assert_job_clear) begin
                @(negedge clk); job_clear = 1'b1;
                @(negedge clk); job_clear = 1'b0;
            end

            p_idx = 0;
            while (p_idx < num_bytes) begin
                if (({$random(seed)} % 100) < gap_pct) begin
                    gap = 1 + {$random(seed)} % 4;
                    while (gap > 0) begin                  // gap: junk that must be ignored
                        @(negedge clk);
                        pix_valid = 1'b0; pix_data = $random(seed); pix_last = $random(seed);
                        gap = gap - 1;
                    end
                end
                @(negedge clk);
                pix_valid = 1'b1;
                pix_data  = src_bytes[p_idx];
                pix_last  = (p_idx == num_bytes - 1);
                @(posedge clk);
                while (pix_ready !== 1'b1) @(posedge clk);  // held until accepted
                p_idx = p_idx + 1;
            end
            @(negedge clk);
            pix_valid = 1'b0; pix_data = 8'd0; pix_last = 1'b0;

            watchdog = 0;
            while (rx_word_idx < num_exp_words && watchdog < 100000) begin
                @(posedge clk);
                watchdog = watchdog + 1;
            end
            if (watchdog >= 100000) begin
                $display("FAIL: Watchdog timeout! Received %0d / %0d words.", rx_word_idx, num_exp_words);
                err_cnt = err_cnt + 1;
            end
            repeat (3) @(posedge clk);                       // no trailing extra word
        end
    endtask

    // =========================================================================
    // Main Test Sequence
    // =========================================================================
    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_io_side.vcd");
            $dumpvars(0, tb_io_side);
        end

        seed      = 32'h2026_1202;
        err_cnt   = 0;
        rst_n     = 1'b0;
        job_clear = 1'b0;
        pix_valid = 1'b0;
        pix_data  = 8'd0;
        pix_last  = 1'b0;
        stall_mode = 0;
        stall_pct  = 0;
        hold_last  = 1'b0;
        words_checked = 0;

        // Power-up asynchronous reset (asserted ONLY once at simulation start)
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // ---------------------------------------------------------------------
        // (a) Full-rate zero-bubble streaming (32 bytes -> 8 consecutive words)
        // ---------------------------------------------------------------------
        $display("=== Test (a): Full-rate zero-bubble streaming (32 bytes -> 8 words) ===");
        run_job(32, 8'h10, 0, 1, 1);

        // ---------------------------------------------------------------------
        // (b) Partial final words of length 1, 2, and 3 bytes (zero-padding)
        // ---------------------------------------------------------------------
        $display("=== Test (b1): Partial final word length 1 (5 bytes -> 2 words) ===");
        run_job(5, 8'hA1, 0, 1, 0);

        $display("=== Test (b2): Partial final word length 2 (6 bytes -> 2 words) ===");
        run_job(6, 8'hB1, 0, 1, 0);

        $display("=== Test (b3): Partial final word length 3 (7 bytes -> 2 words) ===");
        run_job(7, 8'hC1, 0, 1, 0);

        // Edge case: 1-byte total job (length 1 on very first byte)
        $display("=== Test (b4): Single-byte job (1 byte -> 1 word) ===");
        run_job(1, 8'hEE, 0, 1, 0);

        // ---------------------------------------------------------------------
        // (c) Heavy random out_ready stalls (50% random + 8-cycle bursts)
        // ---------------------------------------------------------------------
        $display("=== Test (c1): 50%% random out_ready stalls (63 bytes -> 16 words) ===");
        run_job(63, 8'h30, 1, 1, 0);

        $display("=== Test (c2): Heavy 8-cycle burst + 50%% stalls (97 bytes -> 25 words) ===");
        run_job(97, 8'h50, 2, 1, 0);

        // ---------------------------------------------------------------------
        // (d) Back-to-back jobs with NO rst_n (testing job_clear & natural flush)
        // ---------------------------------------------------------------------
        $display("=== Test (d): Back-to-back jobs with NO rst_n ===");
        // Job 1 ends on a 3-byte partial word under heavy stalls
        run_job(11, 8'h70, 2, 1, 0);
        // Job 2 runs immediately with job_clear = 1 (rst_n untouched)
        run_job(14, 8'h80, 2, 1, 0);
        // Job 3 runs immediately relying purely on pix_last auto-reset (job_clear = 0)
        run_job(9,  8'h90, 2, 0, 0);

        // ---------------------------------------------------------------------
        // (e) 300 random jobs: input gaps, random lengths, long output stalls
        // ---------------------------------------------------------------------
        $display("=== Test (e): 300 random jobs with input gaps and 1..50-cycle output stalls ===");
        stall_mode = 3;
        begin : test_e
            integer j, pcts [0:4];
            pcts[0] = 0; pcts[1] = 25; pcts[2] = 50; pcts[3] = 75; pcts[4] = 90;
            for (j = 0; j < 300; j = j + 1) begin
                stall_pct = pcts[j % 5];
                run_random_job((j < 12) ? j + 1 : 1 + {$random(seed)} % 300,
                               (j % 3) * 20, $random(seed) & 1);
            end
        end

        // ---------------------------------------------------------------------
        // (f) The last word of a job is held by a long stall
        // ---------------------------------------------------------------------
        $display("=== Test (f): 60-cycle stall on the very last word ===");
        stall_mode = 4; hold_last = 1'b0;
        fork
            run_random_job(23, 0, 1);
            begin
                // stall as soon as the last (6th) word is on the output
                wait (rx_word_idx == 5 && out_valid);
                hold_last = 1'b1;
                repeat (60) @(posedge clk);
                hold_last = 1'b0;
            end
        join
        stall_mode = 0;

        // Final Summary
        $display("Words checked: %0d", words_checked);
        if (err_cnt == 0) begin
            $display("PASS: All tb_io_side tests (a, b, c, d, e, f) passed with 0 errors!");
        end else begin
            $display("FAIL: tb_io_side finished with %0d error(s).", err_cnt);
        end

        $finish;
    end

endmodule