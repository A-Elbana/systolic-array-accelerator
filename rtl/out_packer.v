// out_packer.v - packs groups of 1..4 output pixels into 32-bit words (first pixel in [7:0])
//
// Pixels of a job are packed continuously: a group may complete a word that earlier groups
// started, so output rows need not start on a fresh word. Up to 3 leftover bytes are held
// between groups. At most one word leaves per clock.
//
// On the job's last group (pix_last) everything left is flushed, unused upper bytes = 0, and
// the final word carries s_last = 1. If the held bytes plus the last group make more than 4
// bytes, two words are needed: the first leaves with the group, the second in a following
// clock (flush_pend = 1, pix_ready = 0 meanwhile).

module out_packer (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        job_clear,   // 1 = clear state (start && ready edge of a new job)

    // Upstream pixel groups (from the 4 output_stage lanes)
    input  wire        pix_valid,   // a group is offered
    output wire        pix_ready,   // the group is taken on this edge if pix_valid && pix_ready
    input  wire [2:0]  pix_cnt,     // pixels in the group, 1..4 (lanes 0..pix_cnt-1)
    input  wire [31:0] pix_data,    // pixel k in [8k +: 8]; lanes >= pix_cnt are ignored
    input  wire        pix_last,    // the group holds the last pixel of the JOB

    // Downstream words (to skid_buffer)
    input  wire        s_ready,
    output wire        s_valid,
    output wire [31:0] s_data,
    output wire        s_last       // this word is the job's final word
);

    reg [23:0] hold_q;              // held bytes, byte 0 first; bytes >= hcnt_q are 0
    reg [1:0]  hcnt_q;              // number of held bytes, 0..3
    reg        flush_pend_q;        // second word of a two-word final flush is waiting in hold_q

    // Group bytes with the unused lanes forced to 0
    wire [31:0] lane_mask = (pix_cnt >= 3'd4) ? 32'hFFFF_FFFF :
                            (pix_cnt == 3'd3) ? 32'h00FF_FFFF :
                            (pix_cnt == 3'd2) ? 32'h0000_FFFF :
                            (pix_cnt == 3'd1) ? 32'h0000_00FF : 32'h0000_0000;
    wire [31:0] grp       = pix_data & lane_mask;
    wire [2:0]  grp_n     = (pix_cnt > 3'd4) ? 3'd4 : pix_cnt;

    // Held bytes followed by the group bytes (up to 7 bytes)
    wire [55:0] cat   = ({24'd0, grp} << {hcnt_q, 3'b000}) | {32'd0, hold_q};
    wire [2:0]  total = {1'b0, hcnt_q} + grp_n;

    wire emit = pix_valid && ((total >= 3'd4) || pix_last);   // the group sends a word

    assign s_valid   = flush_pend_q ? 1'b1 : emit;
    assign s_data    = flush_pend_q ? {8'd0, hold_q} : cat[31:0];
    assign s_last    = flush_pend_q ? 1'b1 : (pix_last && (total <= 3'd4));
    assign pix_ready = !flush_pend_q && (!emit || s_ready);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hold_q       <= 24'd0;
            hcnt_q       <= 2'd0;
            flush_pend_q <= 1'b0;
        end else if (job_clear) begin
            hold_q       <= 24'd0;
            hcnt_q       <= 2'd0;
            flush_pend_q <= 1'b0;
        end else if (flush_pend_q) begin
            if (s_ready) begin
                hold_q       <= 24'd0;
                hcnt_q       <= 2'd0;
                flush_pend_q <= 1'b0;
            end
        end else if (pix_valid && pix_ready) begin
            if (emit) begin
                // keep the bytes beyond the emitted word (none if total <= 4)
                hold_q       <= cat[55:32];
                hcnt_q       <= (total > 3'd4) ? total[1:0] : 2'd0;   // total - 4
                flush_pend_q <= pix_last && (total > 3'd4);
            end else begin
                hold_q       <= cat[23:0];
                hcnt_q       <= total[1:0];
            end
        end
    end

endmodule
