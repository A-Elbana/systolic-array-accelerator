// systolic_array.v - 8x8 2D Weight-Stationary Systolic Convolver
// Instantiates 64 strictly identical 'pe' cells with nearest-neighbor wiring
// and edge-only I/O. All 64 MACs and 63 additions stay strictly inside the
// 8x8 array; the full 8x8 2D sum exits bottom-right edge PE(7,7) at 1 pix/cyc.

module systolic_array (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        stall,
    input  wire        w_load_en,

    // Top-edge weight shift inputs (col c in [8*c +: 8])
    input  wire [63:0] w_top_flat,

    // Left-edge pixel inputs (row r in [8*r +: 8], pre-skewed by r cycles)
    input  wire [63:0] pix_left_flat,

    // Bottom-right edge output: complete 8x8 2D tile sum from PE(7,7)
    output wire [21:0] vsum_out
);
    // Nearest-neighbor interconnect grids
    wire [7:0]  w_wire    [0:8][0:7];
    wire [7:0]  pix_wire  [0:7][0:8];
    wire [18:0] hsum_wire [0:7][0:8];
    wire [21:0] vsum_wire [0:8][0:7];

    genvar r, c;
    generate
        // Top edge: weight inputs & zero initial vertical sums
        for (c = 0; c < 8; c = c + 1) begin : g_top_edge
            assign w_wire[0][c]    = w_top_flat[8*c +: 8];
            assign vsum_wire[0][c] = 22'd0;
        end

        // Left edge: pixel inputs & zero initial horizontal sums
        for (r = 0; r < 8; r = r + 1) begin : g_left_edge
            assign pix_wire[r][0]  = pix_left_flat[8*r +: 8];
            assign hsum_wire[r][0] = 19'd0;
        end

        // 8x8 = 64 identical PEs
        for (r = 0; r < 8; r = r + 1) begin : g_row
            for (c = 0; c < 8; c = c + 1) begin : g_col
                pe u_pe (
                    .clk       (clk),
                    .rst_n     (rst_n),
                    .stall     (stall),
                    .w_load_en (w_load_en),
                    .w_in      (w_wire[r][c]),
                    .w_out     (w_wire[r+1][c]),
                    .pix_in    (pix_wire[r][c]),
                    .pix_out   (pix_wire[r][c+1]),
                    .hsum_in   (hsum_wire[r][c]),
                    .hsum_out  (hsum_wire[r][c+1]),
                    .vsum_in   (vsum_wire[r][c]),
                    .vsum_out  (vsum_wire[r+1][c])
                );
            end
        end
    endgenerate

    // Bottom-right edge output from PE(7,7)
    assign vsum_out = vsum_wire[8][7];

    // Tie off unused boundary edge wires cleanly for 0 lint warnings
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ok = &{1'b0,
        w_wire[8][0], w_wire[8][1], w_wire[8][2], w_wire[8][3],
        w_wire[8][4], w_wire[8][5], w_wire[8][6], w_wire[8][7],
        pix_wire[0][8], pix_wire[1][8], pix_wire[2][8], pix_wire[3][8],
        pix_wire[4][8], pix_wire[5][8], pix_wire[6][8], pix_wire[7][8],
        hsum_wire[0][8], hsum_wire[1][8], hsum_wire[2][8], hsum_wire[3][8],
        hsum_wire[4][8], hsum_wire[5][8], hsum_wire[6][8], hsum_wire[7][8],
        vsum_wire[8][0], vsum_wire[8][1], vsum_wire[8][2], vsum_wire[8][3],
        vsum_wire[8][4], vsum_wire[8][5], vsum_wire[8][6]
    };
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
