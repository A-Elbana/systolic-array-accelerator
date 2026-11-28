// output_stage.v - 2-Stage Pipelined Rescaler (Zero-Overflow 33-Bit Rounding)
// Rule: out = min(round(acc * M / 2^s), 255), exact half rounds up.
// Flip-flop count: 47 FFs (S1: 32 + 5 + 1 = 38; S2: 8 + 1 = 9).

module output_stage (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        stall,   // 1 = freeze both stages (back-pressure)

    input  wire        in_valid,
    input  wire [23:0] acc_in,  // Full unsigned KxK sum
    input  wire [7:0]  cfg_scale,   // M: 1..255
    input  wire [4:0]  cfg_shift,   // s: 0..31

    output reg         out_valid,
    output reg  [7:0]  pixel_out
);

    // Stage 1: Operand-gated 24x8 unsigned multiply -> exact 32-bit product
    reg        v_s1;
    reg [31:0] prod_s1;
    reg [4:0]  shift_s1;

    wire [23:0] mul_acc = in_valid ? acc_in : 24'd0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v_s1     <= 1'b0;
            prod_s1  <= 32'd0;
            shift_s1 <= 5'd0;
        end else if (!stall) begin
            v_s1     <= in_valid;
            prod_s1  <= mul_acc * cfg_scale;
            shift_s1 <= cfg_shift;
        end
    end

    // Stage 2: 33-bit round-half-up + right shift + saturate to 255
    wire [32:0] bias    = (shift_s1 == 5'd0) ? 33'd0 : (33'd1 << (shift_s1 - 5'd1));
    wire [32:0] rounded = ({1'b0, prod_s1} + bias) >> shift_s1;
    wire [7:0]  clamped = (|rounded[32:8]) ? 8'd255 : rounded[7:0];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            pixel_out <= 8'd0;
        end else if (!stall) begin
            out_valid <= v_s1;
            pixel_out <= clamped;
        end
    end
endmodule
