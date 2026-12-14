// out_packer.v - 4-to-1 LSB-First Byte Packer
// Packs 4 consecutive 8-bit pixels into a 32-bit word:
//   pixel 0 -> [7:0], pixel 1 -> [15:8], pixel 2 -> [23:16], pixel 3 -> [31:24]
// Flushes immediately on pix_last == 1 with unused upper bytes zero-padded.
// Strictly Verilog-2005 compliant (26 FFs total: 3x8-bit lanes + 2-bit counter).

module out_packer (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        job_clear,  // Pulse/level on start && ready to clear state. We can't simply use rst_n because the rst_n is restricted to only being asserted at the beginning of the simulation, and we need to clear the state at the beginning of each new job.

    // Upstream pixel stream (from output_stage)
    input  wire        pix_valid, // Upstream has valid pixel
    output wire        pix_ready, // Back-pressure to upstream pixel source
    input  wire [7:0]  pix_data, // Upstream pixel data
    input  wire        pix_last, // Last pixel of the JOB (never per row or pass)

    // Downstream 32-bit word stream (connects directly to skid_buffer)
    input  wire        s_ready, // Downstream ready (back-pressure)
    output reg         s_valid, // s_data is valid
    output reg  [31:0] s_data // 32-bit packed pixel word
);

    // 3 holding lanes + 2-bit byte counter
    reg [7:0] lane0;
    reg [7:0] lane1;
    reg [7:0] lane2;
    reg [1:0] byte_cnt;

    // A word is emitted on the 4th byte (byte_cnt == 2'd3) OR on pix_last
    wire emit_word = (byte_cnt == 2'd3) || pix_last;

    // Back-pressure rule:
    // - If collecting bytes 0..2 (and not pix_last), we don't emit a word yet -> always ready.
    // - If this pixel completes/flushes a 32-bit word, we can only accept it if
    //   downstream skid_buffer is ready (s_ready == 1).
    assign pix_ready = !emit_word || s_ready;

    // Combinational word assembly (unused upper bytes forced to 8'd0 on partial flush)
    always @(*) begin
        s_valid = pix_valid && emit_word;
        case (byte_cnt)
            2'd0:    s_data = {24'd0, pix_data};
            2'd1:    s_data = {16'd0, pix_data, lane0};
            2'd2:    s_data = {8'd0,  pix_data, lane1, lane0};
            2'd3:    s_data = {pix_data, lane2, lane1, lane0};
            default: s_data = 32'd0;
        endcase
    end

    // Sequential state update
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lane0    <= 8'd0;
            lane1    <= 8'd0;
            lane2    <= 8'd0;
            byte_cnt <= 2'd0;
        end else if (job_clear) begin 
            lane0    <= 8'd0;
            lane1    <= 8'd0;
            lane2    <= 8'd0;
            byte_cnt <= 2'd0;
        end else if (pix_valid && pix_ready) begin
            if (emit_word) begin
                // Word accepted by skid_buffer; reset counter cleanly for next word/job
                byte_cnt <= 2'd0;
                lane0    <= 8'd0;
                lane1    <= 8'd0;
                lane2    <= 8'd0;
            end else begin
                // Store byte in holding lane and increment counter
                case (byte_cnt)
                    2'd0: lane0 <= pix_data;
                    2'd1: lane1 <= pix_data;
                    2'd2: lane2 <= pix_data;
                    default: ; // Should never happen; counter wraps to 0 on 4th byte
                endcase
                byte_cnt <= byte_cnt + 2'd1;
            end
        end
    end

endmodule