`timescale 1ns / 1ps
// tb_io_side.v - Testbench for out_packer.v (4-pixel-wide) + skid_buffer.v (WIDTH 33)
//
// Chain under test: groups of 1..4 pixels -> out_packer (packs LSB first, continuously across
// groups) -> skid_buffer #(33) carrying {last, data} -> out_*.
// A monitor checks on every rising edge that a stalled word (out_valid && !out_ready) is neither
// withdrawn nor changed, that every transferred word matches the expected packing, that the
// last bit is 1 exactly on the job's final word, that no extra words appear, and that
// handshake signals are never X.
//
//   (a)    full rate, 4 pixels per clock: one word per clock, no bubbles
//   (b)    partial last words of 1, 2, 3 bytes (unused bytes must be 0); 1-pixel job
//   (c)    random out_ready stalls (50 %) and 8-cycle stall bursts, random group sizes
//   (d)    back-to-back jobs without reset, with and without job_clear
//   (e)    300 random jobs: random pixels, length 1..300, random group sizes, random GAPS on the
//          pixel input (junk on pix_data/pix_cnt/pix_last), random job_clear, out_ready stalls of
//          1..50 cycles at 0 / 25 / 50 / 75 / 90 %
//   (f)    the very last word of a job held by a 60-cycle out_ready stall
//   (g)    500 random jobs of 1..4000 bytes, random group sizes, random stalls
//   (h)    final flush: the two-word endings (held 3 + last 2/3/4, held 1 + last 4) and the
//          one-word endings (held 0 + last 4, held 2 + last 2), each once at full rate and once
//          with 8-cycle bursts + 50 % stalls; then one two-word ending (held 3 + last 4) with
//          out_ready low for the 5 clocks after the first group is sent
//
// Run:  iverilog -g2005 -Wall -s tb_io_side -o sim_io rtl/skid_buffer.v rtl/out_packer.v tb/tb_io_side.v
//       vvp -n sim_io            (add +vcd to write tb_io_side.vcd)

module tb_io_side;

    reg         clk;
    reg         rst_n;
    reg         job_clear;

    // Upstream pixel groups -> out_packer
    reg         pix_valid;
    wire        pix_ready;
    reg  [2:0]  pix_cnt;
    reg  [31:0] pix_data;
    reg         pix_last;

    // out_packer -> skid_buffer
    wire        s_valid;
    wire        s_ready;
    wire [31:0] s_data;
    wire        s_last;

    // skid_buffer -> outside
    wire        out_valid;
    reg         out_ready;
    wire [31:0] out_data;
    wire        out_last;

    out_packer u_packer (
        .clk       (clk),
        .rst_n     (rst_n),
        .job_clear (job_clear),
        .pix_valid (pix_valid),
        .pix_ready (pix_ready),
        .pix_cnt   (pix_cnt),
        .pix_data  (pix_data),
        .pix_last  (pix_last),
        .s_ready   (s_ready),
        .s_valid   (s_valid),
        .s_data    (s_data),
        .s_last    (s_last)
    );

    skid_buffer #(.WIDTH(33)) u_skid (
        .clk       (clk),
        .rst_n     (rst_n),
        .s_valid   (s_valid),
        .s_ready   (s_ready),
        .s_data    ({s_last, s_data}),
        .m_valid   (out_valid),
        .m_ready   (out_ready),
        .m_data    ({out_last, out_data})
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // Scoreboard
    reg [7:0]  src_bytes [0:4095];
    reg [31:0] exp_words [0:1023];
    integer    num_bytes_job;
    integer    num_exp_words;
    integer    rx_word_idx;
    integer    err_cnt;
    integer    words_checked;
    integer    seed;

    // Group sizes of the current job: fixed pattern (cnt_seq, cnt_len > 0) or random 1..max_cnt
    reg [2:0]  cnt_seq [0:15];
    integer    cnt_len;
    integer    max_cnt;

    // Receiver stall modes: 0 full rate, 1 50 % random, 2 8-cycle bursts + 50 %,
    // 3 stall of 1..50 cycles started with probability stall_pct %, 4 low while hold_last
    integer    stall_mode;
    integer    stall_pct;
    reg        hold_last;
    integer    burst_cnt;

    reg        prev_stalled;
    reg [32:0] prev_out;

    // ---------------------------------------------------------------- monitor
    always @(posedge clk) begin
        if (!rst_n) begin
            prev_stalled <= 1'b0;
            prev_out     <= 33'd0;
        end else begin
            if (prev_stalled) begin
                if (!out_valid) begin
                    $display("FAIL [%0t]: out_valid dropped during a stall", $time);
                    err_cnt = err_cnt + 1;
                end
                if ({out_last, out_data} !== prev_out) begin
                    $display("FAIL [%0t]: word changed during a stall (was %h, now %h)",
                             $time, prev_out, {out_last, out_data});
                    err_cnt = err_cnt + 1;
                end
            end
            if (out_valid === 1'bx || out_valid === 1'bz || pix_ready === 1'bx ||
                pix_ready === 1'bz || s_ready === 1'bx) begin
                $display("FAIL [%0t]: X/Z on a handshake (out_valid=%b pix_ready=%b s_ready=%b)",
                         $time, out_valid, pix_ready, s_ready);
                err_cnt = err_cnt + 1;
            end
            prev_stalled <= (out_valid && !out_ready);
            prev_out     <= {out_last, out_data};

            if (out_valid && out_ready) begin
                if (rx_word_idx >= num_exp_words) begin
                    $display("FAIL [%0t]: extra word %h (expected %0d words)",
                             $time, out_data, num_exp_words);
                    err_cnt = err_cnt + 1;
                end else begin
                    if (out_data !== exp_words[rx_word_idx]) begin
                        $display("FAIL [%0t]: word %0d expected %h got %h",
                                 $time, rx_word_idx, exp_words[rx_word_idx], out_data);
                        err_cnt = err_cnt + 1;
                    end
                    if (out_last !== (rx_word_idx == num_exp_words - 1)) begin
                        $display("FAIL [%0t]: word %0d of %0d has last = %b",
                                 $time, rx_word_idx, num_exp_words, out_last);
                        err_cnt = err_cnt + 1;
                    end
                    rx_word_idx   = rx_word_idx + 1;
                    words_checked = words_checked + 1;
                end
            end
        end
    end

    // ---------------------------------------------------------------- receiver
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_ready <= 1'b0;
            burst_cnt <= 0;
        end else begin
            case (stall_mode)
                0: out_ready <= 1'b1;
                1: out_ready <= ({$random(seed)} % 2) == 0;
                2: begin
                    if (burst_cnt > 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= burst_cnt - 1;
                    end else if (({$random(seed)} % 8) == 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= 7;
                    end else
                        out_ready <= ({$random(seed)} % 2) == 0;
                end
                3: begin
                    if (burst_cnt > 0) begin
                        out_ready <= 1'b0;
                        burst_cnt <= burst_cnt - 1;
                    end else if (({$random(seed)} % 100) < stall_pct) begin
                        out_ready <= 1'b0;
                        burst_cnt <= {$random(seed)} % 50;
                    end else
                        out_ready <= 1'b1;
                end
                4: out_ready <= !hold_last;
                default: out_ready <= 1'b1;
            endcase
        end
    end

    // ---------------------------------------------------------------- helpers
    task make_job;                      // fills src_bytes / exp_words
        input integer nbytes;
        input integer random_data;
        input [7:0]   base_val;
        integer i, w, b;
        reg [31:0] t;
        begin
            num_bytes_job = nbytes;
            num_exp_words = (nbytes + 3) / 4;
            for (i = 0; i < nbytes; i = i + 1)
                src_bytes[i] = random_data ? $random(seed) : base_val + i[7:0];
            for (w = 0; w < num_exp_words; w = w + 1) begin
                t = 32'd0;
                for (b = 0; b < 4; b = b + 1)
                    if (w * 4 + b < nbytes) t[b*8 +: 8] = src_bytes[w * 4 + b];
                exp_words[w] = t;
            end
            rx_word_idx = 0;
        end
    endtask

    // Sends the job in groups; returns the clocks from the first group to the last word out.
    task send_job;
        input  integer gap_pct;         // % of groups preceded by a 1..4-clock gap with junk
        input  integer do_clear;
        output integer total_cycles;
        integer p, n, g, gap, k, watchdog;
        begin
            if (do_clear) begin
                @(negedge clk); job_clear = 1'b1;
                @(negedge clk); job_clear = 1'b0;
            end
            p = 0; g = 0; total_cycles = 0;
            while (p < num_bytes_job) begin
                if (gap_pct > 0 && ({$random(seed)} % 100) < gap_pct) begin
                    gap = 1 + {$random(seed)} % 4;
                    while (gap > 0) begin
                        @(negedge clk);
                        pix_valid = 1'b0; pix_data = $random(seed);
                        pix_cnt = $random(seed); pix_last = $random(seed);
                        gap = gap - 1;
                    end
                end
                n = (cnt_len > 0) ? cnt_seq[g % cnt_len] : 1 + {$random(seed)} % max_cnt;
                if (n > num_bytes_job - p) n = num_bytes_job - p;
                @(negedge clk);
                pix_valid = 1'b1;
                pix_cnt   = n;
                pix_data  = $random(seed);              // junk in unused lanes
                for (k = 0; k < n; k = k + 1) pix_data[k*8 +: 8] = src_bytes[p + k];
                pix_last  = (p + n == num_bytes_job);
                @(posedge clk);
                total_cycles = total_cycles + 1;
                while (pix_ready !== 1'b1) begin
                    @(posedge clk);
                    total_cycles = total_cycles + 1;
                end
                p = p + n; g = g + 1;
            end
            @(negedge clk);
            pix_valid = 1'b0; pix_data = 32'd0; pix_cnt = 3'd0; pix_last = 1'b0;
            watchdog = 0;
            while (rx_word_idx < num_exp_words && watchdog < 100000) begin
                @(posedge clk);
                total_cycles = total_cycles + 1;
                watchdog = watchdog + 1;
            end
            if (watchdog >= 100000) begin
                $display("FAIL: watchdog, received %0d / %0d words", rx_word_idx, num_exp_words);
                err_cnt = err_cnt + 1;
            end
            repeat (3) @(posedge clk);                  // no trailing extra word
        end
    endtask

    task set_pattern2;                  // fixed group pattern a, b, then 4s
        input [2:0] a;
        input [2:0] b;
        begin
            cnt_seq[0] = a; cnt_seq[1] = b; cnt_len = 2;
        end
    endtask

    // ---------------------------------------------------------------- tests
    integer cyc, j, pcts [0:4];

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_io_side.vcd");
            $dumpvars(0, tb_io_side);
        end
        seed = 32'h2026_1215;
        err_cnt = 0; words_checked = 0;
        rst_n = 1'b0; job_clear = 1'b0;
        pix_valid = 1'b0; pix_data = 32'd0; pix_cnt = 3'd0; pix_last = 1'b0;
        stall_mode = 0; stall_pct = 0; hold_last = 1'b0;
        cnt_len = 0; max_cnt = 4;
        num_exp_words = 0; rx_word_idx = 0;

        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // (a) full rate: 32 bytes in 8 groups of 4 -> 8 words in 8 + 2 clocks
        $display("=== (a) full rate, 4 pixels per clock ===");
        stall_mode = 0; cnt_seq[0] = 3'd4; cnt_len = 1;
        make_job(32, 0, 8'h10);
        send_job(0, 1, cyc);
        if (cyc != 8 + 2 + 0) begin
            $display("FAIL: full-rate job took %0d clocks, expected 10", cyc);
            err_cnt = err_cnt + 1;
        end

        // (b) partial last words, single-pixel job
        $display("=== (b) partial last words ===");
        cnt_len = 0; max_cnt = 4;
        make_job(5, 0, 8'hA1); send_job(0, 1, cyc);
        make_job(6, 0, 8'hB1); send_job(0, 1, cyc);
        make_job(7, 0, 8'hC1); send_job(0, 1, cyc);
        make_job(1, 0, 8'hEE); send_job(0, 1, cyc);

        // (c) stalls
        $display("=== (c) random stalls ===");
        stall_mode = 1; make_job(63, 1, 0); send_job(0, 1, cyc);
        stall_mode = 2; make_job(97, 1, 0); send_job(0, 1, cyc);

        // (d) back to back, with and without job_clear
        $display("=== (d) back-to-back jobs ===");
        make_job(11, 1, 0); send_job(0, 1, cyc);
        make_job(14, 1, 0); send_job(0, 1, cyc);
        make_job(9,  1, 0); send_job(0, 0, cyc);

        // (e) 300 random jobs, gaps, long stalls
        $display("=== (e) 300 random jobs, input gaps, 1..50-clock output stalls ===");
        stall_mode = 3;
        pcts[0] = 0; pcts[1] = 25; pcts[2] = 50; pcts[3] = 75; pcts[4] = 90;
        for (j = 0; j < 300; j = j + 1) begin
            stall_pct = pcts[j % 5];
            max_cnt = 1 + j % 4;
            make_job((j < 12) ? j + 1 : 1 + {$random(seed)} % 300, 1, 0);
            send_job((j % 3) * 20, $random(seed) & 1, cyc);
        end
        max_cnt = 4;

        // (f) last word held by a 60-clock stall
        $display("=== (f) 60-clock stall on the last word ===");
        stall_mode = 4; hold_last = 1'b0;
        make_job(23, 1, 0);
        fork
            send_job(0, 1, cyc);
            begin
                wait (rx_word_idx == 5 && out_valid);
                hold_last = 1'b1;
                repeat (60) @(posedge clk);
                hold_last = 1'b0;
            end
        join

        // (g) 500 long random jobs
        $display("=== (g) 500 random jobs of 1..4000 bytes ===");
        stall_mode = 3;
        for (j = 0; j < 500; j = j + 1) begin
            stall_pct = pcts[j % 5];
            make_job(1 + {$random(seed)} % 4000, 1, 0);
            send_job(10, 1, cyc);
        end

        // (h) final flush cases: bytes = a + b; first group a, last group b
        $display("=== (h) final flush: two-word and one-word endings ===");
        for (j = 0; j < 12; j = j + 1) begin
            stall_mode = (j < 6) ? 0 : 2;
            case (j % 6)
                0: begin set_pattern2(3'd3, 3'd2); make_job(5, 1, 0); end  // held 3 + 2
                1: begin set_pattern2(3'd3, 3'd3); make_job(6, 1, 0); end  // held 3 + 3
                2: begin set_pattern2(3'd3, 3'd4); make_job(7, 1, 0); end  // held 3 + 4
                3: begin set_pattern2(3'd1, 3'd4); make_job(5, 1, 0); end  // held 1 + 4
                4: begin set_pattern2(3'd4, 3'd4); make_job(8, 1, 0); end  // held 0 + 4
                5: begin set_pattern2(3'd2, 3'd2); make_job(4, 1, 0); end  // held 2 + 2
            endcase
            send_job(0, 1, cyc);
        end
        cnt_len = 0;
        // two-word ending with out_ready low for 5 clocks around the end
        stall_mode = 4; hold_last = 1'b0;
        set_pattern2(3'd3, 3'd4); make_job(7, 1, 0);
        fork
            send_job(0, 1, cyc);
            begin
                @(posedge clk); hold_last = 1'b1;
                repeat (5) @(posedge clk);
                hold_last = 1'b0;
            end
        join
        cnt_len = 0; stall_mode = 0;

        $display("Words checked: %0d", words_checked);
        if (err_cnt == 0)
            $display("PASS: All tb_io_side tests (a-h) passed with 0 errors!");
        else
            $display("FAIL: tb_io_side finished with %0d error(s).", err_cnt);
        $finish;
    end

endmodule
