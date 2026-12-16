module out_packer (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pix_valid,
    output wire        pix_ready,
    input  wire [7:0]  pix_data,
    input  wire        pix_last,
    output wire        word_valid,
    input  wire        word_ready,
    output reg  [31:0] word_data
);
    reg [1:0] byte_cnt;
    reg [7:0] lane0, lane1, lane2;
    wire emit_word = pix_valid && (byte_cnt == 2'd3 || pix_last);
    assign pix_ready  = (!emit_word) || word_ready;
    assign word_valid = emit_word;
    always @(*) begin
        case (byte_cnt)
            2'd0:    word_data = {24'd0, pix_data};
            2'd1:    word_data = {16'd0, pix_data, lane0};
            2'd2:    word_data = {8'd0,  pix_data, lane1, lane0};
            default: word_data = {pix_data, lane2, lane1, lane0};
        endcase
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            byte_cnt <= 2'd0; lane0 <= 8'd0; lane1 <= 8'd0; lane2 <= 8'd0;
        end else if (pix_valid && pix_ready) begin
            if (byte_cnt == 2'd3 || pix_last) begin
                byte_cnt <= 2'd0; lane0 <= 8'd0; lane1 <= 8'd0; lane2 <= 8'd0;
            end else begin
                case (byte_cnt)
                    2'd0: lane0 <= pix_data;
                    2'd1: lane1 <= pix_data;
                    2'd2: lane2 <= pix_data;
                    default: ;
                endcase
                byte_cnt <= byte_cnt + 2'd1;
            end
        end
    end
endmodule
