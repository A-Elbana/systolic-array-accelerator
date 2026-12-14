// tb_systolic_array.v - Testbench for systolic_array.v (Build Step 2)
//
// The array is fed exactly as the controller will feed it for one 8x8 output tile:
//   - clear the accumulators (1 cycle, mac_valid = 0)
//   - K*(7+K) + 7 ticks: for kernel row i, image row (r + i) enters array row r from the right,
//     skewed by r ticks; weight W[i][j] (+ mac_valid) enters the top at tick i*(7+K) + 7 + j
//   - drain 8 times; drain step d shows PE row (7-d) at the bottom
// Golden sums are computed inside the testbench.
//
// Part A: the original directed tiles (K=3, K=16, fixed data pattern, a stall during the drain).
// Part B: every K = 2..16, random data and all-255 data (largest legal sums), first without and
//         then with random stall cycles during clear, compute and drain; plus 40 random tiles.
//         Tiles run back to back without reset. After each full drain the accumulators must be 0
//         (the drain chain shifts zeros in from the top).
// Part C: "row-tile" feeding (one whole output row per pass, see docs/mem_subsys_explained.md):
//         PE(r,c) computes out[y][8*(7-r)+c]; segments padded to P = 4*ceil((K+7)/4) ticks.
//         Pixels beyond the image are X, proving they only reach discarded outputs.
//
// Run:  iverilog -g2005 -Wall -o sim_sa tb/tb_systolic_array.v rtl/pe.v rtl/systolic_array.v
//       vvp -n sim_sa
module tb_systolic_array;
    reg          clk = 0, rst_n = 0;
    reg          stall = 0, clear_acc = 0, drain_en = 0;
    reg  [63:0]  pix_row_flat = 64'd0;
    reg  [7:0]   weight_in = 8'd0;
    reg          mac_valid_in = 1'b0;
    wire [191:0] drain_out_flat;

    reg [7:0]  img  [0:63][0:79];   // big enough for Part C (N up to 64, reads up to col 79)
    reg [7:0]  kern [0:15][0:15];
    reg [23:0] exp  [0:7][0:7];

    integer errors = 0, checks = 0, tiles = 0;
    integer seed = 32'h5A_0002;
    integer sp = 0;                 // stall probability, in 1/8 units (0 = never)

    systolic_array dut (
        .clk(clk), .rst_n(rst_n),
        .stall(stall), .clear_acc(clear_acc), .drain_en(drain_en),
        .pix_row_flat(pix_row_flat),
        .weight_in(weight_in), .mac_valid_in(mac_valid_in),
        .drain_out_flat(drain_out_flat)
    );

    always #5 clk = ~clk;

    // Inserts 0 or more stall cycles (inputs are irrelevant while stalled: nothing moves)
    task stall_maybe;
        begin
            while (sp > 0 && (($random(seed) & 7) < sp)) begin
                stall = 1'b1;
                pix_row_flat = {$random(seed), $random(seed)};
                weight_in = $random(seed); mac_valid_in = $random(seed);
                @(posedge clk); @(negedge clk);
            end
            stall = 1'b0;
            // The caller sets the real inputs next; mac_valid must not leak out of a stall,
            // because a stray valid bit travels down the array and MACs into the next tile.
            mac_valid_in = 1'b0;
        end
    endtask

    // mode 0 = original fixed pattern, 1 = random, 2 = all 255
    task run_tile;
        input integer K;
        input integer mode;
        integer r, c, i, j, t, tr, ki, rem, total_cyc, dr;
        reg [23:0] got_val;
        begin
            // 1. Image block (7+K)x(7+K), kernel KxK, golden sums
            for (r = 0; r < 7 + K; r = r + 1)
                for (c = 0; c < 7 + K; c = c + 1)
                    img[r][c] = (mode == 0) ? ((r * 17 + c * 31 + K) & 8'hFF) :
                                (mode == 2) ? 8'hFF : $random(seed);
            for (i = 0; i < K; i = i + 1)
                for (j = 0; j < K; j = j + 1)
                    kern[i][j] = (mode == 0) ? ((i * 13 + j * 7 + 3) & 8'hFF) :
                                 (mode == 2) ? 8'hFF : $random(seed);
            for (r = 0; r < 8; r = r + 1)
                for (c = 0; c < 8; c = c + 1) begin
                    exp[r][c] = 24'd0;
                    for (i = 0; i < K; i = i + 1)
                        for (j = 0; j < K; j = j + 1)
                            exp[r][c] = exp[r][c] + img[r+i][c+j] * kern[i][j];
                end

            // 2. Clear all 64 accumulators (junk on data inputs; mac_valid must be 0)
            stall_maybe;
            clear_acc = 1'b1; drain_en = 1'b0; mac_valid_in = 1'b0;
            pix_row_flat = {$random(seed), $random(seed)}; weight_in = $random(seed);
            @(posedge clk); @(negedge clk);
            clear_acc = 1'b0;

            // 3. K*(7+K) + 7 ticks with right-edge row skew
            total_cyc = K * (7 + K) + 7;
            for (t = 0; t < total_cyc; t = t + 1) begin
                stall_maybe;
                mac_valid_in = 1'b0;
                weight_in    = $random(seed);          // meaningless while mac_valid = 0
                if (t < K * (7 + K)) begin
                    ki  = t / (7 + K);
                    rem = t % (7 + K);
                    if (rem >= 7) begin
                        mac_valid_in = 1'b1;
                        weight_in    = kern[ki][rem - 7];
                    end
                end
                for (r = 0; r < 8; r = r + 1) begin
                    tr = t - r;
                    if (tr >= 0 && tr < K * (7 + K))
                        pix_row_flat[8*r +: 8] = img[r + tr / (7 + K)][tr % (7 + K)];
                    else
                        pix_row_flat[8*r +: 8] = $random(seed);
                end
                @(posedge clk);
                @(negedge clk);
            end
            mac_valid_in = 1'b0;

            // 4. Drain all 8 rows (row 7 first), with random stalls between drain steps
            for (dr = 7; dr >= 0; dr = dr - 1) begin
                for (c = 0; c < 8; c = c + 1) begin
                    got_val = drain_out_flat[24*c +: 24];
                    checks = checks + 1;
                    if (got_val !== exp[dr][c]) begin
                        errors = errors + 1;
                        if (errors < 10)
                            $display("FAIL tile %0d K=%0d mode=%0d PE(%0d,%0d): got %0d, exp %0d",
                                     tiles, K, mode, dr, c, got_val, exp[dr][c]);
                    end
                end
                if (mode == 0 && dr == 4) begin
                    // original directed check: a stall during drain freezes the chain
                    drain_en = 1'b1; stall = 1'b1;
                    @(posedge clk); @(negedge clk);
                    stall = 1'b0;
                end
                stall_maybe;
                drain_en = 1'b1;
                @(posedge clk); @(negedge clk);
                drain_en = 1'b0;
            end

            // 5. After 8 drains, zeros have shifted in from the top: every accumulator is 0
            for (c = 0; c < 8; c = c + 1) begin
                checks = checks + 1;
                if (drain_out_flat[24*c +: 24] !== 24'd0) begin
                    errors = errors + 1;
                    if (errors < 10) $display("FAIL tile %0d: col %0d not 0 after full drain", tiles, c);
                end
            end
            tiles = tiles + 1;
        end
    endtask

    // ---------------- Part C: row-tile feeding ----------------
    task run_rowtile_job;
        input integer N;
        input integer K;
        integer O, P, y, r, c, i, j, t, tr, ki, rem, x, col;
        reg [23:0] e;
        begin
            O = N - K + 1;
            P = 4 * ((K + 7 + 3) / 4);
            for (r = 0; r < 64; r = r + 1)
                for (c = 0; c < 80; c = c + 1)
                    img[r][c] = (r < N && c < N) ? $random(seed) : 8'hxx;
            for (i = 0; i < K; i = i + 1)
                for (j = 0; j < K; j = j + 1)
                    kern[i][j] = $random(seed);
            for (y = 0; y < O; y = y + 1) begin
                clear_acc = 1'b1; mac_valid_in = 1'b0;
                @(posedge clk); @(negedge clk);
                clear_acc = 1'b0;
                for (t = 0; t < K * P + 7; t = t + 1) begin
                    mac_valid_in = 1'b0; weight_in = $random(seed);
                    if (t < K * P) begin
                        ki = t / P; rem = t % P;
                        if (rem >= 7 && rem < 7 + K) begin
                            mac_valid_in = 1'b1; weight_in = kern[ki][rem - 7];
                        end
                    end
                    for (r = 0; r < 8; r = r + 1) begin
                        tr = t - r;
                        if (tr >= 0 && tr < K * P) begin
                            x = 8 * (7 - r) + (tr % P);
                            pix_row_flat[8*r +: 8] = (x < 80) ? img[y + tr / P][x] : 8'hxx;
                        end else
                            pix_row_flat[8*r +: 8] = $random(seed);
                    end
                    @(posedge clk); @(negedge clk);
                end
                mac_valid_in = 1'b0;
                for (r = 0; r < 8; r = r + 1) begin       // drain step r -> output cols 8r..8r+7
                    for (c = 0; c < 8; c = c + 1) begin
                        col = 8 * r + c;
                        if (col < O) begin
                            e = 24'd0;
                            for (i = 0; i < K; i = i + 1)
                                for (j = 0; j < K; j = j + 1)
                                    e = e + img[y + i][col + j] * kern[i][j];
                            checks = checks + 1;
                            if (drain_out_flat[24*c +: 24] !== e) begin
                                errors = errors + 1;
                                if (errors < 10)
                                    $display("FAIL row-tile N=%0d K=%0d y=%0d col=%0d: got %0d, exp %0d",
                                             N, K, y, col, drain_out_flat[24*c +: 24], e);
                            end
                        end
                    end
                    drain_en = 1'b1; @(posedge clk); @(negedge clk); drain_en = 1'b0;
                end
            end
            $display("  row-tile job N=%0d K=%0d done (%0d output rows)", N, K, O);
        end
    endtask

    integer K, n;
    initial begin
        #3; @(negedge clk); rst_n = 1'b1;

        // Part A: original directed tiles
        sp = 0;
        run_tile(3, 0);
        run_tile(16, 0);
        $display("Part A done: %0d tiles", tiles);

        // Part B: all K, random and all-255 data, without and with stalls
        for (sp = 0; sp <= 2; sp = sp + 2)
            for (K = 2; K <= 16; K = K + 1) begin
                run_tile(K, 1);
                run_tile(K, 2);
            end
        for (n = 0; n < 40; n = n + 1) begin
            sp = $random(seed) & 3;
            run_tile(2 + ({$random(seed)} % 15), 1);
        end
        sp = 0;
        $display("Part B done: %0d tiles total", tiles);

        // Part C: row-tile feeding
        run_rowtile_job(64, 3);
        run_rowtile_job(17, 3);
        run_rowtile_job(23, 5);
        run_rowtile_job(16, 16);
        run_rowtile_job(20, 16);

        if (errors == 0) $display("ALL_ARRAY_TESTS_PASS (%0d tiles + row-tile jobs, %0d checks clean)", tiles, checks);
        else             $display("ARRAY_TESTS_FAILED (%0d errors in %0d checks)", errors, checks);
        $finish;
    end
endmodule
