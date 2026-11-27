// systolic_array.v - 8x8 Output-Stationary Systolic Array
// Instantiates exactly 64 identical 'pe' cells (2,624 FFs total).

module systolic_array (
    input  wire         clk,
    input  wire         rst_n,

    // Global tile control
    input  wire         stall,
    input  wire         clear_acc,
    input  wire         drain_en,

    // Right-edge pixel inputs (row r in [8*r +: 8], pre-skewed by r cycles)
    input  wire [63:0]  pix_row_flat,

    // Top-edge weight + valid inputs (fed to all 8 columns of row 0)
    input  wire [7:0]   weight_in,
    input  wire         mac_valid_in,

    // Bottom-edge 24-bit drain outputs (col c in [24*c +: 24])
    output wire [191:0] drain_out_flat
);

    // Inter-PE nearest-neighbour wiring grids
    // pix_wire[r][c] carries pixel entering column c from the right (c=8 is right edge)
    wire [7:0]  pix_wire   [0:7][0:8];
    // w_wire[r][c], v_wire[r][c], drain_wire[r][c] enter row r from above (r=0 is top edge)
    wire [7:0]  w_wire     [0:8][0:7];
    wire        v_wire     [0:8][0:7];
    wire [23:0] drain_wire [0:8][0:7];

    genvar r, c;
    generate
        // Connect right-edge pixel inputs (c = 8 -> feeds PE(r, 7).pix_in)
        for (r = 0; r < 8; r = r + 1) begin : g_right_edge
            assign pix_wire[r][8] = pix_row_flat[8*r +: 8];
        end

        // Connect top-edge weight/valid/drain inputs and bottom-edge drain outputs
        for (c = 0; c < 8; c = c + 1) begin : g_top_bot_edge
            assign w_wire[0][c]               = weight_in;
            assign v_wire[0][c]               = mac_valid_in;
            assign drain_wire[0][c]           = 24'd0;
            assign drain_out_flat[24*c +: 24] = drain_wire[8][c];
        end

        // Instantiate 8x8 = 64 identical PEs
        for (r = 0; r < 8; r = r + 1) begin : g_row
            for (c = 0; c < 8; c = c + 1) begin : g_col
                pe u_pe (
                    .clk       (clk),
                    .rst_n     (rst_n),
                    .stall     (stall),
                    .clear_acc (clear_acc),
                    .drain_en  (drain_en),
                    .pix_in    (pix_wire[r][c+1]),
                    .pix_out   (pix_wire[r][c]),
                    .w_in      (w_wire[r][c]),
                    .v_in      (v_wire[r][c]),
                    .w_out     (w_wire[r+1][c]),
                    .v_out     (v_wire[r+1][c]),
                    .drain_in  (drain_wire[r][c]),
                    .drain_out (drain_wire[r+1][c])
                );
            end
        end
    endgenerate
endmodule
