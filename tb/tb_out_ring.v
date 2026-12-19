// tb_out_ring.v - unit test of the output reorder ring and output stream (rtl/out_ring.v)
//
//   iverilog -g2005 -o ring.vvp tb/tb_out_ring.v rtl/out_ring.v && vvp -n ring.vvp
//
// The bench plays the controller and the SRAM around out_ring:
//   - jobs of every output size O = N - K + 1 (1 to 63: N = 16..64, K = 2..16): a clr pulse with the job's O, then its O x O
//     pixels in the order the array finishes them: pass p gives rows 2p (problem B) and
//     2p + 1 (problem A) interleaved pixel by pixel, with the row-end and job-last flags;
//   - random gaps between pixels and random schedule stalls; when the ring is full
//     (full_stall) the pixel is not taken, as the controller stalls;
//   - an SRAM model of port 0 (masked writes) and port 1 (reads, data the cycle after the
//     grant, as the macro gives it), with the read grant taken away at random (the
//     partial-sum reads share port 1);
//   - output back-pressure: out_ready random, with long low phases so the 128-word ring
//     fills up.
// Every word on the output stream is checked against the job's pixels in row-major order,
// 4 per word, byte 0 first, the unused bytes of the last word 0; all_sent must rise only
// after the job's last word. Prints OUT_RING_TESTS_PASSED or OUT_RING_TESTS_FAILED.
`timescale 1ns/1ps
module tb_out_ring;
    reg         clk = 0, rst_n = 0;
    reg         clr = 0;
    reg  [5:0]  clr_o = 0, cfg_o = 0;
    reg  [11:0] total_pix = 0;
    reg  [9:0]  total_words = 0;
    reg         pix_valid = 0, pix_q = 0, pix_row_end = 0, pix_job_last = 0, sched_ok = 1;
    reg  [7:0]  pix = 0;
    wire        full_stall, wr_en, rd_req, out_valid, all_sent;
    wire [3:0]  wr_mask;
    wire [7:0]  wr_addr, rd_addr;
    wire [31:0] wr_data, out_data;
    reg         rd_gnt = 1, out_ready = 1;
    reg  [31:0] rd_data = 0;
    wire        pix_take = sched_ok && !full_stall;

    out_ring dut (.clk(clk), .rst_n(rst_n), .clr(clr), .clr_o(clr_o), .cfg_o(cfg_o),
        .total_pix(total_pix), .total_words(total_words), .pix_valid(pix_valid),
        .pix_take(pix_take), .pix(pix), .pix_q(pix_q), .pix_row_end(pix_row_end),
        .pix_job_last(pix_job_last), .full_stall(full_stall), .wr_en(wr_en),
        .wr_mask(wr_mask), .wr_addr(wr_addr), .wr_data(wr_data), .rd_req(rd_req),
        .rd_addr(rd_addr), .rd_gnt(rd_gnt), .rd_data(rd_data), .out_data(out_data),
        .out_valid(out_valid), .out_ready(out_ready), .all_sent(all_sent));

    always #5 clk = ~clk;

    // ---- SRAM model: inputs registered on the rising edge, access on the falling edge ----
    reg  [31:0] mem [0:255];
    reg         w_q = 0, r_q = 0;
    reg  [3:0]  m_q;
    reg  [7:0]  wa_q, ra_q;
    reg  [31:0] wd_q;
    always @(posedge clk) begin
        w_q <= wr_en; m_q <= wr_mask; wa_q <= wr_addr; wd_q <= wr_data;
        r_q <= rd_req && rd_gnt; ra_q <= rd_addr;
    end
    always @(negedge clk) begin
        if (w_q) begin
            if (m_q[0]) mem[wa_q][7:0]   = wd_q[7:0];
            if (m_q[1]) mem[wa_q][15:8]  = wd_q[15:8];
            if (m_q[2]) mem[wa_q][23:16] = wd_q[23:16];
            if (m_q[3]) mem[wa_q][31:24] = wd_q[31:24];
        end
        if (r_q) rd_data = mem[ra_q];
    end

    // ---- Expected output of the current job ----
    reg  [7:0]  img [0:4095];               // pixel g (row-major) of the current job
    integer     O, nwords, sent, errors = 0, jobs = 0, words = 0, fulls = 0, seed = 21;
    integer     ready_mode = 0, i, j, p, m, r, b;
    reg  [31:0] exp_w;

    always @(posedge clk) if (rst_n) begin
        if (full_stall && pix_valid) fulls = fulls + 1;
        if (out_valid && out_ready) begin
            exp_w = 0;
            for (b = 0; b < 4; b = b + 1)
                if (4*sent + b < O*O) exp_w[8*b +: 8] = img[4*sent + b];
            if (sent >= nwords || out_data !== exp_w) begin
                errors = errors + 1;
                if (errors <= 10) $display("ERROR job %0d (O=%0d) word %0d: %h, expected %h",
                                           jobs, O, sent, out_data, exp_w);
            end
            sent = sent + 1; words = words + 1;
        end
    end
    always @(negedge clk) if (rst_n && !clr) begin
        if (all_sent !== (sent >= nwords)) begin
            errors = errors + 1;
            if (errors <= 10) $display("ERROR job %0d (O=%0d): all_sent %b after %0d of %0d words",
                                       jobs, O, all_sent, sent, nwords);
        end
    end

    // Back-pressure and read grant: 0 = always ready, 1 = random, 2 = mostly stalled
    always @(negedge clk) begin
        rd_gnt   = ($random(seed) & 3) != 0;
        sched_ok = ($random(seed) & 7) != 0;
        case (ready_mode)
            0: out_ready = 1;
            1: out_ready = $random(seed) & 1;
            default: out_ready = ($random(seed) & 15) == 0;
        endcase
    end

    // One pixel, held until it is taken
    task put(input integer g, input q, input row_end, input last);
        begin
            @(negedge clk);
            while (($random(seed) & 3) == 0) begin
                pix_valid = 0; pix = $random(seed); pix_q = $random(seed);
                @(negedge clk);
            end
            pix_valid = 1; pix = img[g]; pix_q = q; pix_row_end = row_end; pix_job_last = last;
            @(posedge clk);
            while (!pix_take) @(posedge clk);
            @(negedge clk);
            pix_valid = 0; pix_row_end = 0; pix_job_last = 0;
        end
    endtask

    task job(input integer o, input integer mode);
        integer n;
        begin
            O = o; nwords = (o*o + 3) / 4; sent = 0;
            for (n = 0; n < o*o; n = n + 1) img[n] = $random(seed);
            @(negedge clk);
            ready_mode = mode;
            clr = 1; clr_o = o; cfg_o = o; total_pix = o*o; total_words = nwords;
            @(negedge clk) clr = 0;
            // pass p: row 2p (B) and row 2p + 1 (A), interleaved
            for (p = 0; 2*p < o; p = p + 1)
                for (m = 0; m < o; m = m + 1)
                    for (r = 2*p; r <= 2*p + 1 && r < o; r = r + 1)
                        put(r*o + m, r[0], m == o - 1, (r == o - 1) && (m == o - 1));
            while (!all_sent) @(negedge clk);
            if (sent != nwords) begin
                errors = errors + 1;
                $display("ERROR job %0d (O=%0d): %0d words sent, %0d expected", jobs, o, sent, nwords);
            end
            jobs = jobs + 1;
            repeat ($random(seed) & 7) @(negedge clk);
        end
    endtask

    // Watchdog: a job may take at most 200,000 cycles (the longest needs about 30,000)
    integer job_cycles = 0, last_jobs = -1;
    always @(posedge clk) begin
        if (jobs != last_jobs) begin last_jobs = jobs; job_cycles = 0; end
        else job_cycles = job_cycles + 1;
        if (job_cycles == 200000) begin
            $display("OUT_RING_TESTS_FAILED (hang: job %0d, O=%0d, %0d of %0d words sent, %0d errors)",
                     jobs, O, sent, nwords, errors);
            $finish;
        end
    end

    initial begin
        O = 0; nwords = 0; sent = 0;
        #32 rst_n = 1;
        for (i = 1; i <= 63; i = i + 1) job(i, i % 3);   // every O, all back-pressure modes
        job(63, 2); job(63, 2); job(62, 2);               // ring full for long stretches
        job(1, 0); job(2, 2); job(63, 0); job(1, 2);
        for (j = 0; j < 20; j = j + 1) job(1 + ($random(seed) & 32'h7FFFFFFF) % 63,
                                           ($random(seed) & 32'h7FFFFFFF) % 3);
        if (errors == 0 && fulls > 0)
            $display("OUT_RING_TESTS_PASSED (%0d jobs, %0d words, %0d cycles with the ring full)",
                     jobs, words, fulls);
        else
            $display("OUT_RING_TESTS_FAILED (%0d errors, %0d jobs, ring full %0d cycles)",
                     errors, jobs, fulls);
        $finish;
    end
endmodule
