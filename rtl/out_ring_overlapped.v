// out_ring_overlapped.v - Output reorder buffer (SRAM ring) and output stream,
// overlapped-jobs version (bonus).  Same as out_ring.v, except that the writer and
// the reader may work on two different jobs (see "Overlapped jobs" below).
//
// The array finishes two output rows at a time, interleaved: row 2p (problem B)
// and row 2p+1 (problem A) alternate pixel by pixel.  The output stream must be
// row-major, so each pixel is written to its own place in a ring of packed output
// words in the SRAM, and a reader sends the words out in order.
//
// Writer: one packer per problem.  Pixel number g (row-major, from 0) belongs to
// word g/4, byte g%4.  A packer collects the bytes of one word and writes them with
// a byte mask when the word is full, at the end of its row (the rest of that word
// belongs to the other problem's row) or at the job's last pixel (the unused upper
// bytes are written as 0).
//
// Reader: every word below both packers' current words is complete.  The reader
// fetches those words through SRAM port 1 (when the partial-sum reads leave it
// free) into a 2-word output queue that drives out_data / out_valid.
//
// Overlapped jobs: the next job is accepted as soon as the current one has written
// its last pixel into the ring, while the reader may still be sending its words.
//   - Word positions are absolute: word w of a job sits at ring position
//     off + w, where off is the end of the previous job (w_off, 10 bits, mod 1024;
//     the SRAM address is the position mod 128).  The ring-full check compares
//     the writer's and the reader's absolute positions, across the job boundary.
//   - The writer always works on the latest accepted job (wjob, a 1-bit job id),
//     whose size comes from the controller (cfg_o, total_pix, total_words).
//   - The reader works on job rjob.  While rjob == wjob it uses the writer's
//     values; when the writer moves on to the next job first, the reader keeps
//     the size and offset of its own job in r_tw_b / r_off_b ("behind").
//   - When the reader has sent every word of its job and the 2-word queue is
//     empty, it pulses done and moves on to the writer's job, if that is a newer
//     one; otherwise it stops (r_act = 0) until the next job is accepted.
//   - room = 0 while the reader is behind: a third job is accepted only after the
//     oldest one is done, so at most two jobs are in flight.
// Flip-flops added: w_off 10, r_off_b 10, r_tw_b 10, wjob 1, rjob 1, r_act 1, done 1.

module out_ring_overlapped (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        clr,             // job accepted (the writer moves to it)
    input  wire [5:0]  clr_o,           // O of the accepted job

    input  wire [5:0]  cfg_o,           // O = N - K + 1
    input  wire [11:0] total_pix,       // O^2
    input  wire [9:0]  total_words,     // ceil(O^2 / 4)

    // Rescaled pixels from the output stage
    input  wire        pix_valid,       // a pixel is at the output stage
    input  wire        pix_take,        // it is taken this cycle (schedule advances)
    input  wire [7:0]  pix,
    input  wire        pix_q,           // 0 = problem B, 1 = problem A
    input  wire        pix_row_end,     // last pixel of its row
    input  wire        pix_job_last,    // last pixel of the job
    output wire        full_stall,      // pixel needs a write, ring is full

    // SRAM write port (port 0 of u_sram_kp)
    output wire        wr_en,
    output wire [3:0]  wr_mask,
    output wire [7:0]  wr_addr,
    output wire [31:0] wr_data,

    // SRAM read port (port 1 of u_sram_kp, shared with partial-sum reads)
    output wire        rd_req,
    output wire [7:0]  rd_addr,
    input  wire        rd_gnt,
    input  wire [31:0] rd_data,         // valid the cycle after the grant

    // Output stream
    output wire [31:0] out_data,
    output wire        out_valid,
    input  wire        out_ready,
    output wire        last_wr,         // the job's last pixel is written this cycle
    output wire        room,            // a new job may be accepted
    output reg         done             // one cycle: the reader's job is completely sent
);
    localparam [10:0] RING = 11'd128;   // words in the ring

    // ---------------- Packers (B = row 2p, A = row 2p+1) ---------------------------
    reg [11:0] g_b, g_a;        // pixel number of the packer's next pixel
    reg [23:0] lane_b, lane_a;  // bytes 0..2 collected for the current word
    reg [1:0]  fb_b, fb_a;      // first byte of the current word owned by the packer

    wire [11:0] g    = pix_q ? g_a    : g_b;
    wire [23:0] lane = pix_q ? lane_a : lane_b;
    wire [1:0]  fb   = pix_q ? fb_a   : fb_b;
    wire [1:0]  b    = g[1:0];
    wire [9:0]  word = g[11:2];

    wire need_wr = pix_valid && ((b == 2'd3) || pix_row_end || pix_job_last);

    // Mask: bytes fb .. b, or fb .. 3 for the job's last word
    wire [3:0] mask_lo = (fb == 2'd0) ? 4'b1111 : (fb == 2'd1) ? 4'b1110 :
                         (fb == 2'd2) ? 4'b1100 : 4'b1000;
    wire [3:0] mask_hi = pix_job_last ? 4'b1111 :
                         (b == 2'd0) ? 4'b0001 : (b == 2'd1) ? 4'b0011 :
                         (b == 2'd2) ? 4'b0111 : 4'b1111;

    reg [31:0] word_data;
    always @(*) begin
        case (b)
            2'd0:    word_data = {24'd0, pix};
            2'd1:    word_data = {16'd0, pix, lane[7:0]};
            2'd2:    word_data = {8'd0,  pix, lane[15:0]};
            default: word_data = {pix, lane};
        endcase
    end

    // ---------------- Jobs of the writer and the reader -----------------------------
    reg  [9:0]  w_off;          // ring position of word 0 of the writer's job
    reg         wjob, rjob;     // job ids (toggle at every accepted job)
    reg         r_act;          // the reader has a job
    reg  [9:0]  r_off_b, r_tw_b;    // offset and size of the reader's job when behind
    wire        r_same = (rjob == wjob);
    wire [9:0]  r_off  = r_same ? w_off       : r_off_b;
    wire [9:0]  r_tw   = r_same ? total_words : r_tw_b;

    reg  [9:0]  rd_w;           // next word of its job to read
    wire [9:0]  w_pos = w_off + word;
    wire [9:0]  r_pos = r_off + rd_w;
    wire [9:0]  ahead = w_pos - r_pos;
    assign full_stall = need_wr && (ahead >= RING[9:0]);

    assign wr_en   = need_wr && pix_take;
    assign wr_mask = mask_lo & mask_hi;
    assign wr_addr = {1'b1, w_pos[6:0]};
    assign wr_data = word_data;

    wire [11:0] g_next = pix_row_end ? g + {6'd0, cfg_o} + 12'd1 : g + 12'd1;

    // Next lanes of the packer that takes the pixel
    reg [23:0] lane_next;
    always @(*) begin
        lane_next = lane;
        if (need_wr)
            lane_next = 24'd0;
        else if (b == 2'd0)
            lane_next[7:0] = pix;
        else if (b == 2'd1)
            lane_next[15:8] = pix;
        else
            lane_next[23:16] = pix;
    end
    wire [1:0] fb_next = need_wr ? g_next[1:0] : fb;
    wire       take    = pix_valid && pix_take;
    assign last_wr = take && pix_job_last;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            g_b <= 12'd0;  lane_b <= 24'd0;  fb_b <= 2'd0;
            g_a <= 12'd0;  lane_a <= 24'd0;  fb_a <= 2'd0;
        end else if (clr) begin
            g_b <= 12'd0;            lane_b <= 24'd0;  fb_b <= 2'd0;
            g_a <= {6'd0, clr_o};    lane_a <= 24'd0;  fb_a <= clr_o[1:0];
        end else if (take) begin
            if (pix_q) begin
                g_a <= g_next;  lane_a <= lane_next;  fb_a <= fb_next;
            end else begin
                g_b <= g_next;  lane_b <= lane_next;  fb_b <= fb_next;
            end
        end
    end

    // ---------------- Completed words ---------------------------------------------
    // A packer that has no more pixels does not hold the frontier back.
    wire [9:0] w_b = (g_b < total_pix) ? g_b[11:2] : total_words;
    wire [9:0] w_a = (g_a < total_pix) ? g_a[11:2] : total_words;
    wire [9:0] w_limit = (w_b < w_a) ? w_b : w_a;
    // A job the writer has left is complete
    wire [9:0] limit = r_same ? w_limit : r_tw_b;

    // ---------------- Reader and 2-word output queue ------------------------------
    reg        infl;
    reg [31:0] q0, q1;
    reg [1:0]  cnt;

    wire pop  = out_valid && out_ready;
    assign rd_req  = r_act && (rd_w < limit) && (({1'b0, cnt} + {2'd0, infl}) < 3'd2);
    assign rd_addr = {1'b1, r_pos[6:0]};

    assign out_valid = (cnt != 2'd0);
    assign out_data  = q0;
    // Every word of the reader's job transferred (r_tw >= 1 for every job)
    wire   r_fin     = r_act && (rd_w == r_tw) && !infl && (cnt == 2'd0);
    assign room      = !(r_act && !r_same);

    // The reader takes a new job when it has none (or finishes its own this cycle)
    // and the writer holds a newer one, or one is accepted this cycle.
    wire r_free = !r_act || r_fin;
    wire r_next = r_free && (clr || !r_same);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_w <= 10'd0;
            infl <= 1'b0;
            q0   <= 32'd0;
            q1   <= 32'd0;
            cnt  <= 2'd0;
        end else begin
            infl <= rd_req && rd_gnt;
            if (rd_req && rd_gnt)
                rd_w <= rd_w + 10'd1;
            // a new job for the reader starts at its word 0 (no read is in flight
            // and the queue is empty then: see the job block below)
            if (r_next)
                rd_w <= 10'd0;

            case ({infl, pop})
                2'b10: begin                        // push
                    if (cnt == 2'd0) q0 <= rd_data; else q1 <= rd_data;
                    cnt <= cnt + 2'd1;
                end
                2'b01: begin                        // pop
                    q0  <= q1;
                    cnt <= cnt - 2'd1;
                end
                2'b11: begin                        // push and pop
                    if (cnt == 2'd1) q0 <= rd_data;
                    else begin q0 <= q1; q1 <= rd_data; end
                end
                default: ;
            endcase
        end
    end
    // ---------------- Job switching ------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_off   <= 10'd0;
            wjob    <= 1'b0;
            rjob    <= 1'b0;
            r_act   <= 1'b0;
            r_off_b <= 10'd0;
            r_tw_b  <= 10'd0;
            done    <= 1'b0;
        end else begin
            done <= r_fin;
            if (clr) begin
                // the writer moves to the accepted job, after the end of the current one
                w_off <= w_off + total_words;
                wjob  <= !wjob;
                // a reader that stays on the current job keeps its offset and size
                if (!r_free) begin
                    r_off_b <= w_off;
                    r_tw_b  <= total_words;
                end
            end
            if (r_next) begin
                r_act <= 1'b1;
                rjob  <= clr ? !wjob : wjob;
            end else if (r_fin) begin
                r_act <= 1'b0;
            end
        end
    end
endmodule
