module skid_buffer #(parameter WIDTH = 32) (
    input  wire             clk,
    input  wire             rst_n,
    input  wire             s_valid,
    output wire             s_ready,
    input  wire [WIDTH-1:0] s_data,
    output reg              m_valid,
    input  wire             m_ready,
    output reg  [WIDTH-1:0] m_data
);
    reg             skid_valid;
    reg [WIDTH-1:0] skid_data;
    assign s_ready = !skid_valid;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_valid    <= 1'b0; m_data    <= {WIDTH{1'b0}};
            skid_valid <= 1'b0; skid_data <= {WIDTH{1'b0}};
        end else if (m_ready || !m_valid) begin
            if (skid_valid) begin
                m_valid <= 1'b1; m_data <= skid_data; skid_valid <= 1'b0;
            end else begin
                m_valid <= s_valid; m_data <= s_data;
            end
        end else if (s_valid && s_ready) begin
            skid_valid <= 1'b1; skid_data <= s_data;
        end
    end
endmodule
