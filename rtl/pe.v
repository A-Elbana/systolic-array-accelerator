// pe.v - Output-Stationary Processing Element for 8x8 Systolic Array
// Flip-flop count: 41 FFs per PE (acc: 24, pix_out: 8, w_out: 8, v_out: 1)
// Dataflow: pixels move right-to-left (1 hop/cyc); weights & valid move
// top-to-bottom (1 hop/cyc); 24-bit partial sum stays in PE.

module pe (
    input  wire        clk,
    input  wire        rst_n,   // Async active-low reset (power-up only)

    // Control signals
    input  wire        stall,   // 1 = freeze all PE state (back-pressure)
    input  wire        clear_acc,   // 1 = zero accumulator at tile start
    input  wire        drain_en,    // 1 = shift acc downward (drain phase)

    // Horizontal pixel stream (Right -> Left)
    input  wire [7:0]  pix_in,
    output reg  [7:0]  pix_out,

    // Vertical weight + valid stream (Top -> Bottom)
    input  wire [7:0]  w_in,
    input  wire        v_in,
    output reg  [7:0]  w_out,
    output reg         v_out,

    // Vertical 24-bit accumulator drain chain (Top -> Bottom)
    input  wire [23:0] drain_in,
    output wire [23:0] drain_out
);
    // 24-bit unsigned accumulator (exact max: 256 * 255 * 255 = 16,646,400 < 2^24)
    reg [23:0] acc;

    // Operand-gated 8x8 unsigned multiplier (saves dynamic power when v_in == 0)
    wire [7:0]  mul_a = v_in ? pix_in : 8'd0;
    wire [7:0]  mul_b = v_in ? w_in   : 8'd0;
    wire [15:0] prod  = mul_a * mul_b;

    // Combinational zero-cost tap of the registered accumulator
    assign drain_out = acc;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            acc     <= 24'd0;
            pix_out <= 8'd0;
            w_out   <= 8'd0;
            v_out   <= 1'b0;
        end else if (!stall) begin
            // 1-hop systolic forwarding registers
            pix_out <= pix_in;
            w_out   <= w_in;
            v_out   <= v_in;

            // Accumulator priority: clear_acc > drain_en > v_in (MAC) > hold
            if (clear_acc) begin
                acc <= 24'd0;
            end else if (drain_en) begin
                acc <= drain_in;
            end else if (v_in) begin
                acc <= acc + {8'd0, prod};
            end
        end
    end
endmodule
