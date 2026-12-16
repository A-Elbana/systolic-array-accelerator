// pe.v - Weight-Stationary Processing Element (identical in all 64 positions)
//
// Dataflow (see docs/design.md, "Compute core"):
//   - The weight stays in the PE (w_act).  A second register (w_sh) receives the
//     weight of the NEXT kernel tile through a top-to-bottom shift chain while the
//     current tile computes; it is copied into w_act when the switch token passes.
//   - The pixel moves one PE per cycle (pix_in -> pix_out, one register).
//   - The partial sum moves one PE per cycle in the opposite direction
//     (sum_out = sum_in + pix_in * w_act, one register).  The array chains the
//     sums of all 64 PEs, so every MAC of an output pixel happens in the array.
//   - The switch token moves with the partial sums (one register per PE).
//
// Flip-flops per PE: w_act 8 + w_sh 8 + pix 8 + sum 24 + token 1 = 49.
// Sum width: 24 bits holds the largest full sum, 256 * 255 * 255 = 16,646,400.

module pe (
    input  wire        clk,
    input  wire        rst_n,      // asynchronous, active-low

    input  wire        stall,      // 1 = hold pixel, sum, token and active weight
    input  wire        sh_shift,   // 1 = shift the shadow weight chain one row down

    // Shadow weight chain (top -> bottom)
    input  wire [7:0]  wsh_in,
    output wire [7:0]  wsh_out,

    // Weight-switch token (travels with the partial sums)
    input  wire        tok_in,
    output reg         tok_out,

    // Pixel stream (one PE per cycle)
    input  wire [7:0]  pix_in,
    output reg  [7:0]  pix_out,

    // Partial-sum stream (one PE per cycle, opposite direction to the pixels)
    input  wire [23:0] sum_in,
    output reg  [23:0] sum_out
);
    reg [7:0] w_sh;     // weight of the next kernel tile
    reg [7:0] w_act;    // weight in use

    assign wsh_out = w_sh;

    // 8 x 8 unsigned product, exact
    wire [15:0] prod = pix_in * w_act;

    // Shadow register: loaded while the array computes, so it ignores stall
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            w_sh <= 8'd0;
        else if (sh_shift)
            w_sh <= wsh_in;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_act   <= 8'd0;
            tok_out <= 1'b0;
            pix_out <= 8'd0;
            sum_out <= 24'd0;
        end else if (!stall) begin
            // The token is one cycle ahead of the first sum of the new tile:
            // that sum already meets the new weight.
            if (tok_in)
                w_act <= w_sh;
            tok_out <= tok_in;
            pix_out <= pix_in;
            sum_out <= sum_in + {8'd0, prod};
        end
    end
endmodule
