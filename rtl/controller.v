// controller.v - WS-2D ULTRA Controller & 4-Phase 8-Row Pixel Feeder
// Features:
//   - On-the-fly row-aligning input unpacker (handles arbitrary N=16..64, K=2..16)
//   - 16-row circular image buffer in 1 KB SRAM (u_sram_img)
//   - 8-cycle top-to-bottom weight loader (once/job for K<=8; 4 tiles/row for K>8)
//   - Zero-conflict 4-phase dual-port SRAM fetcher sustaining 8 pixels/cycle
//   - Exact stall-safe handling with X-driving OpenRAM behavioral models

module controller (
    input  wire        clk,
    input  wire        rst_n,

    // Top-level config & control
    input  wire [6:0]  cfg_image_size,
    input  wire [4:0]  cfg_kernel_size,
    input  wire [7:0]  cfg_scale,
    input  wire [4:0]  cfg_shift,
    input  wire        start,
    output wire        ready,
    output wire        done,

    output reg  [7:0]  lat_scale,
    output reg  [4:0]  lat_shift,

    // Input stream
    input  wire [31:0] in_data,
    input  wire        in_valid,
    output wire        in_ready,

    // Image SRAM (u_sram_img)
    output wire        img_wr_en,
    output wire [7:0]  img_wr_addr,
    output wire [31:0] img_wr_data,
    output wire        img_rd0_en,
    output wire [7:0]  img_rd0_addr,
    input  wire [31:0] img_rd0_data,
    output wire        img_rd1_en,
    output wire [7:0]  img_rd1_addr,
    input  wire [31:0] img_rd1_data,

    // Kernel + Psum SRAM (u_sram_kp)
    output wire        kp_wr_en,
    output wire [7:0]  kp_wr_addr,
    output wire [31:0] kp_wr_data,
    output wire        kp_rd0_en,
    output wire [7:0]  kp_rd0_addr,
    input  wire [31:0] kp_rd0_data,
    output wire        kp_rd1_en,
    output wire [7:0]  kp_rd1_addr,
    input  wire [31:0] kp_rd1_data,

    // 8x8 Systolic Array interface
    output wire        sa_stall,
    output wire        sa_w_load_en,
    output wire [63:0] sa_w_top_flat,
    output wire [63:0] sa_pix_left_flat,
    input  wire [21:0] sa_vsum_out,

    // Output stage + packer + skid buffer interface
    output wire        os_stall,
    output wire        os_in_valid,
    output wire [23:0] os_acc_in,
    input  wire        os_out_valid,
    input  wire        pack_pix_ready,
    output wire        pack_pix_last,
    input  wire        out_valid_top
);
    // -------------------------------------------------------------------------
    // FSM States
    // -------------------------------------------------------------------------
    localparam [2:0]
        S_IDLE          = 3'd0,
        S_LOAD_KERN     = 3'd1,
        S_LOAD_IMG_ROWS = 3'd2,
        S_LOAD_WEIGHTS  = 3'd3,
        S_STREAM_ROW    = 3'd4,
        S_WAIT_OUT      = 3'd5,
        S_DONE          = 3'd6;

    reg [2:0] state;
    reg       rst_done;

    // Latched job configuration
    reg [6:0]  lat_N;          // 16..64
    reg [4:0]  lat_K;          // 2..16
    reg [5:0]  lat_O;          // N - K + 1 (1..63)
    reg [4:0]  row_words;      // ceil(N / 4) (4..16)
    reg        two_tiles;      // 1 if K > 8

    // Input row-aligner state
    reg [55:0] align_buf;
    reg [2:0]  align_cnt;      // 0..7 bytes currently in align_buf
    reg [10:0] rem_words;      // remaining 32-bit in_data words for current phase
    reg [6:0]  ld_row;         // current row being written (0..K-1 or 0..N-1)
    reg [6:0]  ld_col;         // current byte col in row (0..K-1 or 0..N-1)
    reg [6:0]  target_row;     // stop loading image rows once ld_row == target_row

    // Row & kernel-tile loop counters
    reg [5:0]  out_y;          // 0..lat_O-1
    reg        kt_r;           // 0..1
    reg        kt_c;           // 0..1
    reg        weights_loaded; // 1 once K<=8 weights are in the array
    reg [3:0]  w_step;         // 0..8 for S_LOAD_WEIGHTS
    reg [4:0]  w_kr_q;         // latched kernel row for S_LOAD_WEIGHTS

    // Streaming counter & 4-phase pixel feeder
    reg [6:0]  t_cnt;          // 0 .. 24 + lat_O
    reg [1:0]  fetch_p_q;      // latched phase (0..3)
    reg        rd0_valid_q;
    reg        rd1_valid_q;
    reg [7:0]  img_rd0_addr_q;
    reg [7:0]  img_rd1_addr_q;
    reg [7:0]  kp_rd1_addr_q;
    reg        kp_rd1_en_q;

    // 8-row 32-bit word buffers (working set for 8 active systolic rows)
    reg [31:0] row_buf [0:7];

    // Residual skew shift registers: depth ceil(r/2) = {0, 1, 1, 2, 2, 3, 3, 4}
    reg [7:0]  sk1_0;
    reg [7:0]  sk2_0;
    reg [7:0]  sk3_0, sk3_1;
    reg [7:0]  sk4_0, sk4_1;
    reg [7:0]  sk5_0, sk5_1, sk5_2;
    reg [7:0]  sk6_0, sk6_1, sk6_2;
    reg [7:0]  sk7_0, sk7_1, sk7_2, sk7_3;

    // 2-stage last-pixel marker aligned with 2-stage output_stage
    reg        last_s1, last_s2;
    reg [1:0]  drain_cnt;

    // -------------------------------------------------------------------------
    // Top-level handshakes
    // -------------------------------------------------------------------------
    assign ready = rst_done && (state == S_IDLE);
    assign done  = (state == S_DONE);

    // -------------------------------------------------------------------------
    // Input Row-Aligner Combinational Logic
    // -------------------------------------------------------------------------
    wire       in_load_kern = (state == S_LOAD_KERN);
    wire       in_load_img  = (state == S_LOAD_IMG_ROWS);
    wire       in_loading   = in_load_kern || in_load_img;

    wire [6:0] cur_row_len  = in_load_kern ? {2'd0, lat_K} : lat_N;
    wire [6:0] row_rem      = cur_row_len - ld_col;
    wire [2:0] need_bytes   = (row_rem >= 7'd4) ? 3'd4 : row_rem[2:0];

    wire       need_more_rows = in_load_kern ? (ld_row < {2'd0, lat_K})
                                             : (ld_row < target_row);

    wire       emit_word    = in_loading && need_more_rows && (align_cnt >= need_bytes);
    wire [2:0] cnt_after_em = emit_word ? (align_cnt - need_bytes) : align_cnt;
    wire       can_accept   = in_loading && need_more_rows && (rem_words != 11'd0) && (cnt_after_em <= 3'd3);

    assign in_ready = can_accept;
    wire   take_in  = can_accept && in_valid;

    // Padded 32-bit word to write into SRAM
    reg [31:0] aligned_word;
    always @(*) begin
        case (need_bytes)
            3'd1:    aligned_word = {24'd0, align_buf[7:0]};
            3'd2:    aligned_word = {16'd0, align_buf[15:0]};
            3'd3:    aligned_word = {8'd0,  align_buf[23:0]};
            default: aligned_word = align_buf[31:0];
        endcase
    end

    // Shift buffer next state
    wire [55:0] shifted_buf = emit_word ? (align_buf >> {need_bytes, 3'b000}) : align_buf;
    wire [55:0] next_buf    = take_in   ? (shifted_buf | ({24'd0, in_data} << {cnt_after_em, 3'b000}))
                                        : shifted_buf;
    wire [2:0]  next_cnt    = take_in   ? (cnt_after_em + 3'd4) : cnt_after_em;

    // -------------------------------------------------------------------------
    // Stall & Tile Status Signals
    // -------------------------------------------------------------------------
    wire is_first_tile = (!two_tiles) || (!kt_r && !kt_c);
    wire is_last_tile  = (!two_tiles) || (kt_r && kt_c);
    wire is_last_row   = (out_y == (lat_O - 6'd1));

    // Stall compute/output pipeline whenever output_stage holds a valid pixel
    // and out_packer cannot accept it (downstream out_ready == 0)
    wire pipe_stall    = os_out_valid && !pack_pix_ready;
    wire compute_stall = (state == S_STREAM_ROW) && pipe_stall;

    assign sa_stall = compute_stall;
    assign os_stall = pipe_stall;

    // -------------------------------------------------------------------------
    // Weight Loading (S_LOAD_WEIGHTS)
    // -------------------------------------------------------------------------
    wire [4:0] w_req_kr = {1'b0, kt_r, 3'd0} + (5'd7 - {1'b0, w_step});
    wire       w_req_en = (state == S_LOAD_WEIGHTS) && (w_step < 4'd8);

    assign sa_w_load_en = (state == S_LOAD_WEIGHTS) && (w_step >= 4'd1);

    wire       w_row_ok   = (w_kr_q < lat_K);
    wire       w_hi_ok    = ({1'b0, kt_c, 3'd0} + 5'd4) < lat_K;
    wire [31:0] w_lo_word = w_row_ok ? kp_rd0_data : 32'd0;
    wire [31:0] w_hi_word = (w_row_ok && w_hi_ok) ? kp_rd1_data : 32'd0;

    // Horizontal flip: PE(r, c) holds W[r][7 - c]
    assign sa_w_top_flat = {
        w_lo_word[7:0],   w_lo_word[15:8],  w_lo_word[23:16], w_lo_word[31:24],
        w_hi_word[7:0],   w_hi_word[15:8],  w_hi_word[23:16], w_hi_word[31:24]
    };

    // -------------------------------------------------------------------------
    // 4-Phase Image SRAM Fetcher & Output Stream Control (S_STREAM_ROW)
    // -------------------------------------------------------------------------
    wire [1:0] fetch_p    = t_cnt[1:0];
    wire [4:0] fetch_w_rel = t_cnt[6:2];
    wire [4:0] fetch_w_abs = {3'd0, kt_c, 1'b0} + fetch_w_rel;

    wire [6:0] base_row   = {1'b0, out_y} + {3'd0, kt_r, 3'd0};
    wire [6:0] req_row_a  = base_row + {4'd0, fetch_p, 1'b0};
    wire [6:0] req_row_b  = req_row_a + 7'd1;

    wire       req_a_ok   = (req_row_a < target_row) && (fetch_w_abs < row_words);
    wire       req_b_ok   = (req_row_b < target_row) && (fetch_w_abs < row_words);

    wire [7:0] req_addr_a = {req_row_a[3:0], fetch_w_abs[3:0]};
    wire [7:0] req_addr_b = {req_row_b[3:0], fetch_w_abs[3:0]};

    // Image SRAM port muxing (hold previous read address when stalled so OpenRAM dout stays valid)
    assign img_wr_en    = in_load_img && emit_word;
    assign img_wr_addr  = {ld_row[3:0], ld_col[5:2]};
    assign img_wr_data  = aligned_word;

    assign img_rd0_en   = (state == S_STREAM_ROW) && (compute_stall ? rd0_valid_q : req_a_ok);
    assign img_rd0_addr = compute_stall ? img_rd0_addr_q : req_addr_a;
    assign img_rd1_en   = (state == S_STREAM_ROW) && (compute_stall ? rd1_valid_q : req_b_ok);
    assign img_rd1_addr = compute_stall ? img_rd1_addr_q : req_addr_b;

    // Unskewed byte selection from row_buf[0..7]
    wire [1:0] bidx_p0 = t_cnt[1:0] - 2'd2; // rows 0, 1
    wire [1:0] bidx_p1 = t_cnt[1:0] - 2'd3; // rows 2, 3
    wire [1:0] bidx_p2 = t_cnt[1:0];        // rows 4, 5
    wire [1:0] bidx_p3 = t_cnt[1:0] - 2'd1; // rows 6, 7

    wire [7:0] raw_pix0 = row_buf[0][{bidx_p0, 3'b000} +: 8];
    wire [7:0] raw_pix1 = row_buf[1][{bidx_p0, 3'b000} +: 8];
    wire [7:0] raw_pix2 = row_buf[2][{bidx_p1, 3'b000} +: 8];
    wire [7:0] raw_pix3 = row_buf[3][{bidx_p1, 3'b000} +: 8];
    wire [7:0] raw_pix4 = row_buf[4][{bidx_p2, 3'b000} +: 8];
    wire [7:0] raw_pix5 = row_buf[5][{bidx_p2, 3'b000} +: 8];
    wire [7:0] raw_pix6 = row_buf[6][{bidx_p3, 3'b000} +: 8];
    wire [7:0] raw_pix7 = row_buf[7][{bidx_p3, 3'b000} +: 8];

    // Left-edge skewed pixel inputs to 8x8 systolic array
    assign sa_pix_left_flat = {
        sk7_3, sk6_2, sk5_2, sk4_1, sk3_1, sk2_0, sk1_0, raw_pix0
    };

    // Output valid window: t_cnt = 25 .. 24 + lat_O (exact latency of PE(7,7).vsum_out)
    wire [6:0] t_last_out   = 7'd24 + {1'b0, lat_O};
    wire       out_pix_fire = (state == S_STREAM_ROW) && (t_cnt >= 7'd25) && (t_cnt <= t_last_out);
    wire [5:0] out_x        = t_cnt[5:0] - 6'd25; // 0 .. lat_O - 1

    // Psum read window (1 cycle ahead of out_pix_fire): t_cnt = 24 .. 23 + lat_O
    wire       psum_rd_fire = (state == S_STREAM_ROW) && !is_first_tile &&
                              (t_cnt >= 7'd24) && (t_cnt < t_last_out);
    wire [5:0] psum_rd_x    = t_cnt[5:0] - 6'd24;

    // Single 24-bit in-place psum accumulator for K > 8
    wire [23:0] prev_psum   = is_first_tile ? 24'd0 : kp_rd1_data[23:0];
    wire [23:0] total_psum  = prev_psum + {2'd0, sa_vsum_out};

    // Kernel + Psum SRAM (u_sram_kp) port muxing
    wire       psum_wr_fire = out_pix_fire && !is_last_tile && !compute_stall;

    assign kp_wr_en    = (in_load_kern && emit_word) || psum_wr_fire;
    assign kp_wr_addr  = in_load_kern ? {2'b00, ld_row[3:0], ld_col[3:2]}
                                      : {2'b01, out_x};
    assign kp_wr_data  = in_load_kern ? aligned_word : {8'd0, total_psum};

    assign kp_rd0_en   = w_req_en;
    assign kp_rd0_addr = {2'b00, w_req_kr[3:0], kt_c, 1'b0};

    assign kp_rd1_en   = w_req_en ||
                         ((state == S_STREAM_ROW) && (compute_stall ? kp_rd1_en_q : psum_rd_fire));
    assign kp_rd1_addr = w_req_en      ? {2'b00, w_req_kr[3:0], kt_c, 1'b1}
                       : compute_stall ? kp_rd1_addr_q
                                       : {2'b01, psum_rd_x};

    // Drive output_stage on the last kernel tile
    assign os_in_valid   = out_pix_fire && is_last_tile;
    assign os_acc_in     = total_psum;
    assign pack_pix_last = last_s2;

    // -------------------------------------------------------------------------
    // Helper calculations for start
    // -------------------------------------------------------------------------
    wire [9:0]  start_k_sq      = {5'd0, cfg_kernel_size} * {5'd0, cfg_kernel_size};
    wire [9:0]  start_k_sq_p3   = start_k_sq + 10'd3;
    wire [7:0]  start_k_words   = start_k_sq_p3[9:2];

    wire [13:0] lat_n_sq        = {7'd0, lat_N} * {7'd0, lat_N};
    wire [13:0] lat_n_sq_p3     = lat_n_sq + 14'd3;
    wire [10:0] img_total_words = lat_n_sq_p3[12:2];

    wire [6:0]  start_n_p3      = cfg_image_size + 7'd3;
    wire [6:0]  start_o_full    = cfg_image_size - {2'd0, cfg_kernel_size} + 7'd1;

    // Unused bit tie-off for 0 Verilator warnings
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ok = &{1'b0,
        start_k_sq_p3[1:0], lat_n_sq_p3[13], lat_n_sq_p3[1:0],
        start_n_p3[1:0], start_o_full[6], kp_rd1_data[31:24]
    };
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------------------------------------
    // Sequential FSM & Datapath Registers
    // -------------------------------------------------------------------------
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rst_done       <= 1'b0;
            state          <= S_IDLE;
            lat_N          <= 7'd0;
            lat_K          <= 5'd0;
            lat_O          <= 6'd0;
            lat_scale      <= 8'd0;
            lat_shift      <= 5'd0;
            row_words      <= 5'd0;
            two_tiles      <= 1'b0;
            align_buf      <= 56'd0;
            align_cnt      <= 3'd0;
            rem_words      <= 11'd0;
            ld_row         <= 7'd0;
            ld_col         <= 7'd0;
            target_row     <= 7'd0;
            out_y          <= 6'd0;
            kt_r           <= 1'b0;
            kt_c           <= 1'b0;
            weights_loaded <= 1'b0;
            w_step         <= 4'd0;
            w_kr_q         <= 5'd0;
            t_cnt          <= 7'd0;
            fetch_p_q      <= 2'd0;
            rd0_valid_q    <= 1'b0;
            rd1_valid_q    <= 1'b0;
            img_rd0_addr_q <= 8'd0;
            img_rd1_addr_q <= 8'd0;
            kp_rd1_addr_q  <= 8'd0;
            kp_rd1_en_q    <= 1'b0;
            for (i = 0; i < 8; i = i + 1) begin
                row_buf[i] <= 32'd0;
            end
            sk1_0 <= 8'd0;
            sk2_0 <= 8'd0;
            sk3_0 <= 8'd0; sk3_1 <= 8'd0;
            sk4_0 <= 8'd0; sk4_1 <= 8'd0;
            sk5_0 <= 8'd0; sk5_1 <= 8'd0; sk5_2 <= 8'd0;
            sk6_0 <= 8'd0; sk6_1 <= 8'd0; sk6_2 <= 8'd0;
            sk7_0 <= 8'd0; sk7_1 <= 8'd0; sk7_2 <= 8'd0; sk7_3 <= 8'd0;
            last_s1   <= 1'b0;
            last_s2   <= 1'b0;
            drain_cnt <= 2'd0;
        end else begin
            rst_done <= 1'b1;

            // Advance 2-stage last-pixel marker in lockstep with output_stage
            if (!pipe_stall) begin
                last_s1 <= out_pix_fire && is_last_tile && is_last_row && (t_cnt == t_last_out);
                last_s2 <= last_s1;
            end

            case (state)
                S_IDLE: begin
                    if (rst_done && start) begin
                        lat_N          <= cfg_image_size;
                        lat_K          <= cfg_kernel_size;
                        lat_O          <= start_o_full[5:0];
                        lat_scale      <= cfg_scale;
                        lat_shift      <= cfg_shift;
                        row_words      <= start_n_p3[6:2];
                        two_tiles      <= (cfg_kernel_size > 5'd8);
                        align_buf      <= 56'd0;
                        align_cnt      <= 3'd0;
                        rem_words      <= {3'd0, start_k_words};
                        ld_row         <= 7'd0;
                        ld_col         <= 7'd0;
                        target_row     <= {2'd0, cfg_kernel_size};
                        out_y          <= 6'd0;
                        kt_r           <= 1'b0;
                        kt_c           <= 1'b0;
                        weights_loaded <= 1'b0;
                        state          <= S_LOAD_KERN;
                    end
                end

                S_LOAD_KERN: begin
                    if (emit_word || take_in) begin
                        align_buf <= next_buf;
                        align_cnt <= next_cnt;
                    end
                    if (take_in) begin
                        rem_words <= rem_words - 11'd1;
                    end
                    if (emit_word) begin
                        if (ld_col + {4'd0, need_bytes} >= {2'd0, lat_K}) begin
                            ld_col <= 7'd0;
                            if (ld_row + 7'd1 == {2'd0, lat_K}) begin
                                // Kernel completely loaded; start loading first K image rows
                                ld_row    <= 7'd0;
                                align_buf <= 56'd0;
                                align_cnt <= 3'd0;
                                rem_words <= img_total_words;
                                state     <= S_LOAD_IMG_ROWS;
                            end else begin
                                ld_row <= ld_row + 7'd1;
                            end
                        end else begin
                            ld_col <= ld_col + 7'd4;
                        end
                    end
                end

                S_LOAD_IMG_ROWS: begin
                    if (emit_word || take_in) begin
                        align_buf <= next_buf;
                        align_cnt <= next_cnt;
                    end
                    if (take_in) begin
                        rem_words <= rem_words - 11'd1;
                    end
                    if (emit_word) begin
                        if (ld_col + {4'd0, need_bytes} >= lat_N) begin
                            ld_col <= 7'd0;
                            ld_row <= ld_row + 7'd1;
                            if (ld_row + 7'd1 == target_row) begin
                                // All required image rows for current out_y are in u_sram_img
                                if (!two_tiles && weights_loaded) begin
                                    t_cnt       <= 7'd0;
                                    rd0_valid_q <= 1'b0;
                                    rd1_valid_q <= 1'b0;
                                    kp_rd1_en_q <= 1'b0;
                                    state       <= S_STREAM_ROW;
                                end else begin
                                    w_step <= 4'd0;
                                    state  <= S_LOAD_WEIGHTS;
                                end
                            end
                        end else begin
                            ld_col <= ld_col + 7'd4;
                        end
                    end
                end

                S_LOAD_WEIGHTS: begin
                    w_kr_q <= w_req_kr;
                    if (w_step == 4'd8) begin
                        weights_loaded <= 1'b1;
                        t_cnt          <= 7'd0;
                        rd0_valid_q    <= 1'b0;
                        rd1_valid_q    <= 1'b0;
                        kp_rd1_en_q    <= 1'b0;
                        state          <= S_STREAM_ROW;
                    end else begin
                        w_step <= w_step + 4'd1;
                    end
                end

                S_STREAM_ROW: begin
                    if (!compute_stall) begin
                        // Capture previous cycle's image SRAM reads into row_buf
                        if (t_cnt != 7'd0) begin
                            row_buf[{fetch_p_q, 1'b0}] <= rd0_valid_q ? img_rd0_data : 32'd0;
                            row_buf[{fetch_p_q, 1'b1}] <= rd1_valid_q ? img_rd1_data : 32'd0;
                        end

                        // Latch current request metadata for next cycle
                        fetch_p_q      <= fetch_p;
                        rd0_valid_q    <= req_a_ok;
                        rd1_valid_q    <= req_b_ok;
                        img_rd0_addr_q <= req_addr_a;
                        img_rd1_addr_q <= req_addr_b;
                        kp_rd1_en_q    <= psum_rd_fire;
                        kp_rd1_addr_q  <= {2'b01, psum_rd_x};

                        // Advance residual skew registers
                        sk1_0 <= raw_pix1;
                        sk2_0 <= raw_pix2;
                        sk3_0 <= raw_pix3; sk3_1 <= sk3_0;
                        sk4_0 <= raw_pix4; sk4_1 <= sk4_0;
                        sk5_0 <= raw_pix5; sk5_1 <= sk5_0; sk5_2 <= sk5_1;
                        sk6_0 <= raw_pix6; sk6_1 <= sk6_0; sk6_2 <= sk6_1;
                        sk7_0 <= raw_pix7; sk7_1 <= sk7_0; sk7_2 <= sk7_1; sk7_3 <= sk7_2;

                        if (t_cnt == t_last_out) begin
                            // Finished streaming this kernel tile for out_y
                            if (!is_last_tile) begin
                                // Advance to next kernel tile (0,0)->(0,1)->(1,0)->(1,1)
                                if (!kt_c) begin
                                    kt_c <= 1'b1;
                                end else begin
                                    kt_c <= 1'b0;
                                    kt_r <= 1'b1;
                                end
                                w_step <= 4'd0;
                                state  <= S_LOAD_WEIGHTS;
                            end else if (!is_last_row) begin
                                // Advance to next output row & load 1 new image row
                                out_y      <= out_y + 6'd1;
                                kt_r       <= 1'b0;
                                kt_c       <= 1'b0;
                                target_row <= target_row + 7'd1;
                                state      <= S_LOAD_IMG_ROWS;
                            end else begin
                                // All output rows finished; drain output_stage + skid_buffer
                                drain_cnt <= 2'd2;
                                state     <= S_WAIT_OUT;
                            end
                        end else begin
                            t_cnt <= t_cnt + 7'd1;
                        end
                    end
                end

                S_WAIT_OUT: begin
                    if (!pipe_stall) begin
                        if (drain_cnt != 2'd0) begin
                            drain_cnt <= drain_cnt - 2'd1;
                        end else if (!out_valid_top) begin
                            state <= S_DONE;
                        end
                    end
                end

                S_DONE: begin
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
