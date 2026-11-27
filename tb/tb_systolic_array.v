module tb_systolic_array;
    reg          clk = 0, rst_n = 0;
    reg          stall = 0, clear_acc = 0, drain_en = 0;
    reg  [63:0]  pix_row_flat = 64'd0;
    reg  [7:0]   weight_in = 8'd0;
    reg          mac_valid_in = 1'b0;
    wire [191:0] drain_out_flat;

    reg [7:0]  img  [0:22][0:22];   // Max 8 + 16 - 1 = 23
    reg [7:0]  kern [0:15][0:15];
    reg [23:0] exp  [0:7][0:7];

    integer errors = 0;

    systolic_array dut (
        .clk(clk), .rst_n(rst_n),
        .stall(stall), .clear_acc(clear_acc), .drain_en(drain_en),
        .pix_row_flat(pix_row_flat),
        .weight_in(weight_in), .mac_valid_in(mac_valid_in),
        .drain_out_flat(drain_out_flat)
    );

    always #5 clk = ~clk;

    task run_tile;
        input integer K;
        integer r, c, i, j, t, tr, ki, rem, ki_r, x_rel, total_cyc, dr;
        reg [23:0] got_val;
        begin
            // 1. Populate deterministic image & kernel and compute golden sums
            for (r = 0; r < 7 + K; r = r + 1)
                for (c = 0; c < 7 + K; c = c + 1)
                    img[r][c] = ((r * 17 + c * 31 + K) & 8'hFF);
            for (i = 0; i < K; i = i + 1)
                for (j = 0; j < K; j = j + 1)
                    kern[i][j] = ((i * 13 + j * 7 + 3) & 8'hFF);

            for (r = 0; r < 8; r = r + 1) begin
                for (c = 0; c < 8; c = c + 1) begin
                    exp[r][c] = 24'd0;
                    for (i = 0; i < K; i = i + 1)
                        for (j = 0; j < K; j = j + 1)
                            exp[r][c] = exp[r][c] + img[r+i][c+j] * kern[i][j];
                end
            end

            // 2. Clear all 64 accumulators for 1 cycle
            @(negedge clk);
            clear_acc = 1'b1; drain_en = 1'b0; mac_valid_in = 1'b0;
            pix_row_flat = 64'd0; weight_in = 8'd0;
            @(posedge clk);
            @(negedge clk); clear_acc = 1'b0;

            // 3. Stream K*(7+K) + 7 flush cycles with right-edge row skew
            total_cyc = K * (7 + K) + 7;
            for (t = 0; t < total_cyc; t = t + 1) begin
                if (t < K * (7 + K)) begin
                    ki  = t / (7 + K);
                    rem = t % (7 + K);
                    if (rem >= 7) begin
                        mac_valid_in = 1'b1;
                        weight_in    = kern[ki][rem - 7];
                    end else begin
                        mac_valid_in = 1'b0;
                        weight_in    = 8'd0;
                    end
                end else begin
                    mac_valid_in = 1'b0;
                    weight_in    = 8'd0;
                end

                for (r = 0; r < 8; r = r + 1) begin
                    tr = t - r;
                    if (tr >= 0 && tr < K * (7 + K)) begin
                        ki_r  = tr / (7 + K);
                        x_rel = tr % (7 + K);
                        pix_row_flat[8*r +: 8] = img[r + ki_r][x_rel];
                    end else begin
                        pix_row_flat[8*r +: 8] = 8'd0;
                    end
                end
                @(posedge clk);
                @(negedge clk);
            end
            mac_valid_in = 1'b0; pix_row_flat = 64'd0; weight_in = 8'd0;

            // 4. Drain all 8 rows (Row 7 down to Row 0), testing stall on Row 4
            for (dr = 7; dr >= 0; dr = dr - 1) begin
                for (c = 0; c < 8; c = c + 1) begin
                    got_val = drain_out_flat[24*c +: 24];
                    if (got_val !== exp[dr][c]) begin
                        $display("FAIL K=%0d PE(%0d,%0d): got %0d, exp %0d",
                                 K, dr, c, got_val, exp[dr][c]);
                        errors = errors + 1;
                    end
                end
                if (dr == 4) begin
                    // Insert 1 back-pressure stall cycle mid-drain
                    drain_en = 1'b1; stall = 1'b1;
                    @(posedge clk); @(negedge clk);
                    stall = 1'b0;
                end
                drain_en = 1'b1;
                @(posedge clk); @(negedge clk);
                drain_en = 1'b0;
            end
            $display("DONE tile K=%0d (64 outputs checked, %0d cycles)", K, total_cyc);
        end
    endtask

    initial begin
        #3; @(negedge clk); rst_n = 1'b1;
        run_tile(3);
        run_tile(16);
        if (errors == 0) $display("ALL_ARRAY_TESTS_PASS (128/128 outputs exact)");
        else             $display("ARRAY_TESTS_FAILED (%0d errors)", errors);
        $finish;
    end
endmodule
