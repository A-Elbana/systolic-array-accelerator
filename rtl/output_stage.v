// output_stage.v - 2-stage rescaler: out = min(round(acc * M / 2^s), 255)
//
// Every sum that leaves the array passes through this pipeline:
//   - a full K x K sum (in_psum = 0) is rescaled; the 8-bit pixel leaves stage 2;
//   - a tile partial sum (in_psum = 1, kernels larger than 8 x 8) is multiplied by 1
//     and leaves stage 1 unchanged, to be written back to the partial-sum SRAM.
// The two kinds never meet in the same cycle (see controller.v), so the partial
// sums need no pipeline registers of their own.
// Exact halves round up; results above 255 saturate.
//
// Flip-flops: stage 1 = 1 + 1 + 32 + 5 + MW; stage 2 = 1 + 8 + MW.

module output_stage #(
    parameter MW = 9                    // width of the metadata that travels along
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          stall,         // 1 = hold both stages

    input  wire          in_valid,
    input  wire          in_psum,       // 1 = tile partial sum, 0 = full sum
    input  wire [23:0]   acc_in,
    input  wire [MW-1:0] meta_in,
    input  wire [7:0]    cfg_scale,     // M: 1..255
    input  wire [4:0]    cfg_shift,     // s: 0..31

    // Stage 1: partial sum ready to be written back
    output wire          psum_valid,
    output wire [23:0]   psum_data,
    output reg  [MW-1:0] meta_s1,

    // Stage 2: rescaled pixel
    output reg           out_valid,
    output reg  [7:0]    pixel_out,
    output reg  [MW-1:0] meta_out
);
    // ---------------- Stage 1: 24 x 8 multiply (operands held at 0 when idle) ----
    reg        v_s1;
    reg        psum_s1;
    reg [31:0] prod_s1;
    reg [4:0]  shift_s1;

    wire [23:0] mul_a = in_valid ? acc_in : 24'd0;
    wire [7:0]  mul_b = in_psum ? 8'd1 : cfg_scale;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v_s1     <= 1'b0;
            psum_s1  <= 1'b0;
            prod_s1  <= 32'd0;
            shift_s1 <= 5'd0;
            meta_s1  <= {MW{1'b0}};
        end else if (!stall) begin
            v_s1     <= in_valid;
            psum_s1  <= in_valid && in_psum;
            prod_s1  <= mul_a * mul_b;
            shift_s1 <= cfg_shift;
            meta_s1  <= meta_in;
        end
    end

    assign psum_valid = v_s1 && psum_s1;
    assign psum_data  = prod_s1[23:0];

    // ---------------- Stage 2: round half up, shift, saturate --------------------
    wire [32:0] bias    = (shift_s1 == 5'd0) ? 33'd0 : (33'd1 << (shift_s1 - 5'd1));
    wire [32:0] rounded = ({1'b0, prod_s1} + bias) >> shift_s1;
    wire [7:0]  clamped = (|rounded[32:8]) ? 8'd255 : rounded[7:0];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            pixel_out <= 8'd0;
            meta_out  <= {MW{1'b0}};
        end else if (!stall) begin
            out_valid <= v_s1 && !psum_s1;
            pixel_out <= clamped;
            meta_out  <= meta_s1;
        end
    end
endmodule
