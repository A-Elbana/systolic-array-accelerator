// skid_buffer.v - Zero-Bubble 1-Deep Elastic Register (66 FFs for WIDTH=32)
// CMPG307 VLSI Course Project (Fall 2026)

module skid_buffer #(parameter WIDTH = 32) (
    input  wire             clk,
    input  wire             rst_n,

    // Upstream (from out_packer)
    input  wire             s_valid,
    output wire             s_ready,
    input  wire [WIDTH-1:0] s_data,

    // Downstream (to conv_accel out_valid/out_ready/out_data)
    output reg              m_valid,
    input  wire             m_ready,
    output reg  [WIDTH-1:0] m_data
);
    reg             skid_valid;
    reg [WIDTH-1:0] skid_data;

    // Purely registered back-pressure: breaks combinational ready loops
    assign s_ready = !skid_valid;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_valid    <= 1'b0;
            m_data     <= {WIDTH{1'b0}};
            skid_valid <= 1'b0;
            skid_data  <= {WIDTH{1'b0}};
        end else if (m_ready || !m_valid) begin
            // Downstream accepts (or main slot empty): drain skid first
            if (skid_valid) begin
                m_valid    <= 1'b1;
                m_data     <= skid_data;
                skid_valid <= 1'b0;
            end else begin
                m_valid <= s_valid;
                m_data  <= s_data;
            end
        end else if (s_valid && s_ready) begin
            // Downstream stalled while m_valid=1: catch incoming word
            skid_valid <= 1'b1;
            skid_data  <= s_data;
        end
    end
endmodule