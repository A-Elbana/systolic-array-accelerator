// systolic_array.v - 8 x 8 Weight-Stationary Systolic Array (64 identical PEs)
//
// Connections (neighbours only, one register per hop, edge-only I/O):
//   - Partial sums follow a snake through all 64 PEs.  Chain position
//     k = 8*r + u (u = 0..7 along the row):
//        even rows: sums move right -> left (u = 7 - c), entering at column 7;
//        odd rows : sums move left -> right (u = c),     entering at column 0.
//     Row r's last PE passes its sum down to row r+1.  The chain enters at
//     PE(0,7) (sum_in, tok_in) and leaves at PE(7,7) (sum_out): edge PEs only.
//   - Pixels move along each row opposite to the sums: they enter even rows at
//     column 0 (left edge) and odd rows at column 7 (right edge).
//   - Shadow weights shift top -> bottom down each column (sh_top enters row 0).
//
// Because pixels and sums move in opposite directions (one PE per cycle each),
// a sum meets every second pixel of its row's stream.  The controller interleaves
// two output rows (problems A and B) in alternate cycles, so every PE does a useful
// MAC in every cycle.

module systolic_array (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        stall,       // 1 = hold the array (back-pressure)
    input  wire        sh_shift,    // shift the shadow weights one row down
    input  wire [63:0] sh_top,      // shadow weight entering column c: [8c +: 8]

    input  wire        tok_in,      // weight-switch token into chain position 0
    input  wire [23:0] sum_in,      // partial sum into chain position 0
    input  wire [63:0] feed,        // pixel entering row r: [8r +: 8]

    output wire [23:0] sum_out      // partial sum leaving chain position 63
);
    wire [23:0] chain_sum [0:64];   // chain_sum[k] = input of chain position k
    wire        chain_tok [0:64];
    wire [7:0]  pix_q     [0:63];   // pix_out of PE(r,c), index 8r + c
    wire [7:0]  wsh_q     [0:63];   // shadow weight of PE(r,c), index 8r + c

    assign chain_sum[0] = sum_in;
    assign chain_tok[0] = tok_in;
    assign sum_out      = chain_sum[64];

    genvar r, c;
    generate
        for (r = 0; r < 8; r = r + 1) begin : g_row
            for (c = 0; c < 8; c = c + 1) begin : g_col
                // Chain position of PE(r,c)
                localparam integer K = 8 * r + (((r % 2) == 0) ? (7 - c) : c);

                // Pixel input: from the row's feeding edge or from the neighbour
                wire [7:0] pix_in;
                if ((r % 2) == 0) begin : g_even
                    if (c == 0) begin : g_edge
                        assign pix_in = feed[8*r +: 8];
                    end else begin : g_inner
                        assign pix_in = pix_q[8*r + c - 1];
                    end
                end else begin : g_odd
                    if (c == 7) begin : g_edge
                        assign pix_in = feed[8*r +: 8];
                    end else begin : g_inner
                        assign pix_in = pix_q[8*r + c + 1];
                    end
                end

                // Shadow weight input: from the top edge or from the PE above
                wire [7:0] wsh_in;
                if (r == 0) begin : g_top
                    assign wsh_in = sh_top[8*c +: 8];
                end else begin : g_below
                    assign wsh_in = wsh_q[8*(r-1) + c];
                end

                pe u_pe (
                    .clk      (clk),
                    .rst_n    (rst_n),
                    .stall    (stall),
                    .sh_shift (sh_shift),
                    .wsh_in   (wsh_in),
                    .wsh_out  (wsh_q[8*r + c]),
                    .tok_in   (chain_tok[K]),
                    .tok_out  (chain_tok[K+1]),
                    .pix_in   (pix_in),
                    .pix_out  (pix_q[8*r + c]),
                    .sum_in   (chain_sum[K]),
                    .sum_out  (chain_sum[K+1])
                );
            end
        end
    endgenerate

    // Values that leave the array and are not used: the pixel at the far edge of
    // each row, the shadow weights of the bottom row and the last token.
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ok = &{1'b0,
        pix_q[7],  pix_q[8],  pix_q[23], pix_q[24],
        pix_q[39], pix_q[40], pix_q[55], pix_q[56],
        wsh_q[56], wsh_q[57], wsh_q[58], wsh_q[59],
        wsh_q[60], wsh_q[61], wsh_q[62], wsh_q[63],
        chain_tok[64]};
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
