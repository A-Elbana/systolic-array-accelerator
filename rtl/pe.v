// pe.v - 2D Weight-Stationary Processing Element (Kung 1982)
// Strictly identical across all 64 PEs in the 8x8 systolic array.
// - Weights shift top-to-bottom (1 hop/cycle) when w_load_en=1.
// - Pixels move left-to-right at 2 cycles/hop (pix_d1 -> pix_out).
// - Horizontal partial sums move left-to-right at 1 cycle/hop (19-bit exact).
// - Vertical partial sums move top-to-bottom at 1 cycle/hop (22-bit exact).

module pe (
    input  wire        clk,
    input  wire        rst_n,      // Async active-low reset

    // Global control
    input  wire        stall,      // 1 = freeze all PE registers
    input  wire        w_load_en,  // 1 = shift weights top -> bottom

    // Vertical weight shift chain (Top -> Bottom)
    input  wire [7:0]  w_in,
    output wire [7:0]  w_out,

    // Horizontal pixel stream (Left -> Right, 2 cycles/hop)
    input  wire [7:0]  pix_in,
    output reg  [7:0]  pix_out,

    // Horizontal partial-sum stream (Left -> Right, 1 cycle/hop)
    input  wire [18:0] hsum_in,
    output reg  [18:0] hsum_out,

    // Vertical partial-sum stream (Top -> Bottom, 1 cycle/hop)
    input  wire [21:0] vsum_in,
    output reg  [21:0] vsum_out
);
    reg [7:0] w_reg;
    reg [7:0] pix_d1;

    assign w_out = w_reg;

    // 8x8 unsigned product (exact 16-bit)
    wire [15:0] prod = pix_in * w_reg;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_reg    <= 8'd0;
            pix_d1   <= 8'd0;
            pix_out  <= 8'd0;
            hsum_out <= 19'd0;
            vsum_out <= 22'd0;
        end else if (!stall) begin
            if (w_load_en) begin
                w_reg <= w_in;
            end else begin
                pix_d1   <= pix_in;
                pix_out  <= pix_d1;
                hsum_out <= hsum_in + {3'd0, prod};
                vsum_out <= vsum_in + {3'd0, hsum_out};
            end
        end
    end
endmodule
