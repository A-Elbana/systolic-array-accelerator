`timescale 1ns/1ps
// tb_array_feed.v - mem_subsys pixel feeder + systolic_array working together (real SRAM models)
//
// This testbench plays the part of the (future) controller for the compute phase only:
//   1. writes the kernel and the image into the SRAMs exactly as the input stream delivers them
//      (continuous row-major words, last word zero-padded);
//   2. runs every 8x8 output tile, feeding the array from the SRAMs with the turn-taking
//      schedule described in rtl/mem_subsys.v and docs/mem_subsys_explained.md;
//   3. drains each tile and checks every valid output sum against a golden sum computed here.
// No stalls: the feeder and the array run every clock.
//
// Two mappings of output pixels onto the 64 PEs are tested, both fed by the same schedule:
//   row  mode (THE DESIGN)  : PE(r,c) computes out[y][8*(7-r)+c], one whole output row per pass;
//                             draining (bottom row first) then yields the row in order
//   tile mode (alternative) : PE(r,c) computes out[Tr+r][Tc+c] for an 8x8 output tile. Kept as a
//                             regression in case the design goes back to 8x8 tiles + u_out_sram
//                             (docs/mem_subsys_explained.md section 6)
//
// Schedule of one pass (a row pass or a tile; cycle 0 = first clock row 0 presents a pixel):
//   P = 4*ceil((K+7)/4)    : one kernel row's pixel run, rounded up to whole words
//   T = K*P + 7            : compute clocks (last 7 let the last weights reach row 7)
//   row r presents the pixels of its stream one per clock from cycle r on; word m of its stream
//   (pixels 4m..4m+3) must be requested at cycle 4m + r - 2. So on cycle c the requests are for
//   rows p = (c+2) mod 4 (lane X) and p+4 (lane Y).
//   Word m of row r: kernel row i = m / (P/4), column x = 4*(m mod P/4),
//                    row mode : byte address = (y + i)*N + 8*(7-r) + x      (any alignment)
//                    tile mode: byte address = (Tr + r + i)*N + Tc + x
//   Weight W[i][j] with mac_valid at cycle i*P + 7 + j (kernel byte read one cycle earlier).
//   clear_acc at cycle -1; after cycle T-1 the array is drained 8 times.
//
//   PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
//   M=$PDK/libs.ref/sky130_sram_macros/verilog
//   iverilog -g2005 -Wall -s tb_array_feed -o sim_feed tb/tb_array_feed.v rtl/pe.v \
//            rtl/systolic_array.v rtl/mem_subsys.v \
//            $M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v
//   vvp -n sim_feed
module tb_array_feed;
    reg clk = 0, rst_n = 0;

    // mem_subsys controls
    reg         img_wr_en = 0; reg [9:0] img_wr_waddr = 0; reg [31:0] img_wr_data = 0;
    reg         fxe = 0, fye = 0; reg [2:0] fxr = 0, fyr = 0; reg [11:0] fxa = 0, fya = 0;
    wire [63:0] row_pixels;
    reg         kwe = 0; reg [5:0] kwa = 0; reg [31:0] kwd = 0;
    reg         kre = 0; reg [7:0] kra = 0; wire [7:0] kd;

    // array controls
    reg          clear_acc = 0, drain_en = 0, mac_valid = 0;
    wire [191:0] drain_out;

    mem_subsys u_mem (
        .clk(clk), .rst_n(rst_n), .job_clear(1'b0),
        .img_wr_en(img_wr_en), .img_wr_waddr(img_wr_waddr), .img_wr_data(img_wr_data),
        .feed_x_en(fxe), .feed_x_row(fxr), .feed_x_baddr(fxa),
        .feed_y_en(fye), .feed_y_row(fyr), .feed_y_baddr(fya),
        .row_pixels(row_pixels),
        .kern_wr_en(kwe), .kern_wr_waddr(kwa), .kern_wr_data(kwd),
        .kern_rd_en(kre), .kern_rd_baddr(kra), .kern_rd_data(kd)
    );
    defparam u_mem.u_img_sram0.VERBOSE = 0;
    defparam u_mem.u_img_sram1.VERBOSE = 0;
    defparam u_mem.u_kern_sram.VERBOSE = 0;

    systolic_array u_sa (
        .clk(clk), .rst_n(rst_n),
        .stall(1'b0), .clear_acc(clear_acc), .drain_en(drain_en),
        .pix_row_flat(row_pixels),           // straight from the row registers
        .weight_in(kd), .mac_valid_in(mac_valid),  // straight from the kernel SRAM
        .drain_out_flat(drain_out)
    );

    always #5 clk = ~clk;

    reg [7:0] img [0:4095];
    reg [7:0] ker [0:255];
    integer seed = 32'hFEED_0007, errors = 0, checks = 0, tile_cycles = 0;

    // Write a job's kernel and image the way the input side will: continuous packed words
    task load_job;
        input integer N;
        input integer K;
        input integer kind;           // 0 random, 1 all 255
        integer p, w;
        reg [31:0] d;
        begin
            for (p = 0; p < K * K; p = p + 1) ker[p] = (kind == 1) ? 8'hFF : $random(seed);
            for (p = 0; p < N * N; p = p + 1) img[p] = (kind == 1) ? 8'hFF : $random(seed);
            for (w = 0; w < (K * K + 3) / 4; w = w + 1) begin
                for (p = 0; p < 4; p = p + 1) d[8*p +: 8] = (4*w + p < K * K) ? ker[4*w + p] : 8'd0;
                kwe = 1; kwa = w; kwd = d; @(negedge clk);
            end
            kwe = 0;
            for (w = 0; w < (N * N + 3) / 4; w = w + 1) begin
                for (p = 0; p < 4; p = p + 1) d[8*p +: 8] = (4*w + p < N * N) ? img[4*w + p] : 8'd0;
                img_wr_en = 1; img_wr_waddr = w; img_wr_data = d; @(negedge clk);
            end
            img_wr_en = 0;
        end
    endtask

    // Byte address of word m of array row r's pixel stream.
    // tile mode: array row r reads image row Tr+r+i from column Tc
    // row mode : every array row reads image row y+i (y = Tr), from column 8*(7-r)
    reg row_mode = 1'b0;
    function [11:0] word_addr;
        input integer N, K, P, Tr, Tc, r, m;
        integer i, x;
        begin
            i = m / (P / 4);
            x = 4 * (m % (P / 4));
            if (row_mode) word_addr = (Tr + i) * N + 8 * (7 - r) + x;
            else          word_addr = (Tr + r + i) * N + Tc + x;   // truncated to 12 bits
        end
    endfunction

    task run_tile;
        input integer N, K, Tr, Tc;
        integer P, T, c, p, m, wt, i, j, r, col, O;
        reg [23:0] e;
        begin
            P = 4 * ((K + 7 + 3) / 4);
            T = K * P + 7;
            O = N - K + 1;
            for (c = -2; c < T; c = c + 1) begin
                // feed lanes: rows p and p+4, word m
                p = (c + 2) % 4;
                m = (c + 2 - p) / 4;
                fxe = (m >= 0 && m < K * P / 4);
                fxr = p; fxa = word_addr(N, K, P, Tr, Tc, p, m);
                fye = (m - 1 >= 0 && m - 1 < K * P / 4);
                fyr = p + 4; fya = word_addr(N, K, P, Tr, Tc, p + 4, m - 1);
                // weight for the NEXT cycle: read the kernel byte now
                wt = c + 1;
                kre = 1'b0;
                if (wt >= 0 && wt < K * P && (wt % P) >= 7 && (wt % P) < 7 + K) begin
                    kre = 1'b1; kra = (wt / P) * K + (wt % P) - 7;
                end
                // this cycle's weight is valid?
                mac_valid = (c >= 0 && c < K * P && (c % P) >= 7 && (c % P) < 7 + K);
                clear_acc = (c == -1);
                @(negedge clk);
                tile_cycles = tile_cycles + 1;
            end
            fxe = 0; fye = 0; kre = 0; mac_valid = 0; clear_acc = 0;
            // drain: step d shows PE row 7-d
            for (r = 7; r >= 0; r = r - 1) begin
                for (col = 0; col < 8; col = col + 1)
                    if (row_mode ? (8 * (7 - r) + col < O) : (Tr + r < O && Tc + col < O)) begin
                        e = 24'd0;
                        for (i = 0; i < K; i = i + 1)
                            for (j = 0; j < K; j = j + 1)
                                e = e + ker[i * K + j] * (row_mode ?
                                        img[(Tr + i) * N + 8 * (7 - r) + col + j] :
                                        img[(Tr + r + i) * N + Tc + col + j]);
                        checks = checks + 1;
                        if (drain_out[24*col +: 24] !== e) begin
                            errors = errors + 1;
                            if (errors < 10)
                                $display("FAIL %0s N=%0d K=%0d pass(%0d,%0d) PE(%0d,%0d): got %0d, exp %0d",
                                         row_mode ? "row" : "tile", N, K, Tr, Tc, r, col,
                                         drain_out[24*col +: 24], e);
                        end
                    end
                drain_en = 1; @(negedge clk); drain_en = 0;
                tile_cycles = tile_cycles + 1;
            end
        end
    endtask

    task run_job;
        input integer N;
        input integer K;
        input integer kind;
        integer O, Tr, Tc, start_cycles;
        begin
            O = N - K + 1;
            load_job(N, K, kind);
            start_cycles = tile_cycles;
            for (Tr = 0; Tr < O; Tr = Tr + 8)
                for (Tc = 0; Tc < O; Tc = Tc + 8)
                    run_tile(N, K, Tr, Tc);
            $display("  tile mode N=%0d K=%0d (%0s): %0d tiles, %0d compute+drain cycles", N, K,
                     (kind == 1) ? "all 255" : "random", ((O + 7) / 8) * ((O + 7) / 8),
                     tile_cycles - start_cycles);
        end
    endtask

    // Row mode: one pass per output row y (run_tile with Tr = y; Tc unused)
    task run_row_job;
        input integer N;
        input integer K;
        input integer kind;
        integer O, y, start_cycles;
        begin
            O = N - K + 1;
            load_job(N, K, kind);
            row_mode = 1'b1;
            start_cycles = tile_cycles;
            for (y = 0; y < O; y = y + 1) run_tile(N, K, y, 0);
            row_mode = 1'b0;
            $display("  row  mode N=%0d K=%0d (%0s): %0d passes, %0d compute+drain cycles", N, K,
                     (kind == 1) ? "all 255" : "random", O, tile_cycles - start_cycles);
        end
    endtask

    initial begin
        #12 rst_n = 1;
        @(negedge clk);
        // ROW MODE (the design)
        // the two graded jobs
        run_row_job(64, 3, 0);
        run_row_job(64, 16, 0);
        // unaligned image rows (N not a multiple of 4), small/large K, edge cases
        run_row_job(17, 3, 0);
        run_row_job(19, 5, 0);
        run_row_job(31, 7, 0);
        run_row_job(63, 2, 0);
        run_row_job(37, 9, 0);
        run_row_job(23, 16, 0);
        run_row_job(16, 16, 1);   // single output, largest sum
        run_row_job(16, 2, 0);
        run_row_job(45, 13, 1);   // all 255, unaligned
        // TILE MODE (alternative, kept as regression for a possible revert)
        run_job(64, 3, 0);
        run_job(64, 16, 0);
        run_job(17, 3, 0);
        run_job(37, 9, 1);
        run_job(16, 16, 1);
        run_job(16, 2, 0);
        if (errors == 0) $display("ALL_ARRAY_FEED_TESTS_PASS (%0d outputs checked)", checks);
        else             $display("ARRAY_FEED_TESTS_FAILED (%0d errors in %0d outputs)", errors, checks);
        $finish;
    end
endmodule
