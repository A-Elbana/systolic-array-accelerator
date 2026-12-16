// CMPG307 VLSI Course Project (Fall 2026) - Build Step 6

module controller (
    input  wire        clk,
    input  wire        rst_n,

    // Top-level config & handshake
    input  wire [6:0]  cfg_image_size,
    input  wire [4:0]  cfg_kernel_size,
    input  wire [7:0]  cfg_scale,
    input  wire [4:0]  cfg_shift,
    input  wire        start,
    output wire        ready,
    output wire        done,

    // Input stream control
    input  wire        in_valid,
    output wire        in_ready,

    // Latched rescale config to output_stage
    output reg  [7:0]  lat_scale,
    output reg  [4:0]  lat_shift,

    // Memory subsystem write/read controls
    output wire        img_wr_en,
    output wire [9:0]  img_wr_addr,
    output wire        img_rd0_en,
    output wire [11:0] img_rd0_byte_addr,
    input  wire [7:0]  img_rd0_byte_out,
    output wire        img_rd1_en,
    output wire [11:0] img_rd1_byte_addr,
    input  wire [7:0]  img_rd1_byte_out,

    output wire        kern_wr_en,
    output wire [5:0]  kern_wr_addr,
    output wire        kern_rd_en,
    output wire [7:0]  kern_rd_byte_addr,
    input  wire [7:0]  kern_rd_byte_out,

    output wire        out_wr_en,
    output wire [2:0]  out_wr_row,
    output wire [5:0]  out_wr_col,
    output wire [7:0]  out_wr_byte,
    output wire        out_rd_en,
    output wire [2:0]  out_rd_row,
    output wire [5:0]  out_rd_col,
    input  wire [7:0]  out_rd_byte_out,

    // Skew + systolic array controls
    output wire        skew_en,
    output wire        skew_clear,
    output wire [63:0] pix_skew_in_flat,
    output wire        sa_stall,
    output wire        sa_clear_acc,
    output wire        sa_drain_en,
    output wire [7:0]  sa_weight_in,
    output wire        sa_mac_valid_in,

    // Output stage interface
    output wire        os_in_valid,
    output wire [2:0]  os_drain_col_sel,
    input  wire        os_out_valid,
    input  wire [7:0]  os_pixel_out,

    // Output packer & skid status
    output wire        pack_pix_valid,
    input  wire        pack_pix_ready,
    output wire [7:0]  pack_pix_data,
    output wire        pack_pix_last,
    input  wire        skid_m_valid,
    input  wire        skid_s_ready
);
    localparam [3:0]
        S_IDLE       = 4'd0,
        S_LOAD_KERN  = 4'd1,
        S_LOAD_IMG   = 4'd2,
        S_TILE_CLEAR = 4'd3,
        S_COMPUTE    = 4'd4,
        S_DRAIN      = 4'd5,
        S_STREAM_OUT = 4'd6,
        S_WAIT_IO    = 4'd7,
        S_DONE       = 4'd8;

    reg [3:0]  state;
    reg        rst_done;
    reg [6:0]  lat_N;
    reg [4:0]  lat_K;
    reg [5:0]  lat_O;           // O = N - K + 1 (1..63)
    reg [6:0]  kern_words_m1;   // ceil(K^2 / 4) - 1
    reg [10:0] img_words_m1;    // ceil(N^2 / 4) - 1
    reg [10:0] wr_cnt;

    // Tile & strip coordinates
    reg [5:0]  tile_r, tile_c;  // Top-left of active 8x8 tile (multiples of 8)

    // Compute fetch counters
    reg [1:0]  phase;           // 0..3 (4 cycles per systolic tick)
    reg [3:0]  ki;              // 0..K-1
    reg [4:0]  p_col;           // 0..K+6
    reg        is_flush;
    reg [2:0]  flush_cnt;       // 0..6 (7 flush ticks)
    reg        tick_ready;
    reg        fetch_done;
    reg [7:0]  row_pix [0:5];   // Holds rows 0..5 while rows 6..7 arrive
    reg        inb_a_q, inb_b_q;
    reg [7:0]  w_latched;
    reg        w_valid_latched;
    reg        w_req_valid_q;

    // Drain counters & 2-stage coordinate pipeline matching output_stage
    reg [2:0]  drain_r, drain_c;
    reg        drain_feeding;
    reg [1:0]  drain_tail;
    reg [2:0]  dr_s1, dc_s1, dr_s2, dc_s2, dr_s3, dc_s3;

    // Stream-out counters (2-phase stall-safe handshake)
    reg [2:0]  so_r;
    reg [5:0]  so_c;
    reg        so_phase;        // 0 = issue SRAM read, 1 = hold pix_valid until ready

    // --- Derived Combinational Signals ---
    assign ready      = rst_done && (state == S_IDLE);
    assign done       = (state == S_DONE);
    assign in_ready   = (state == S_LOAD_KERN) || (state == S_LOAD_IMG);

    assign kern_wr_en   = (state == S_LOAD_KERN) && in_valid;
    assign kern_wr_addr = wr_cnt[5:0];
    assign img_wr_en    = (state == S_LOAD_IMG)  && in_valid;
    assign img_wr_addr  = wr_cnt[9:0];

    // Image dual-read address generation (1 multiplier shared by Port A & Port B)
    wire [7:0]  row_a_ext   = {2'b00, tile_r} + {4'b0000, ki} + {5'b00000, phase, 1'b0};
    wire [7:0]  row_b_ext   = row_a_ext + 8'd1;
    wire [7:0]  col_ext     = {2'b00, tile_c} + {3'b000, p_col};
    wire        do_fetch    = (state == S_COMPUTE) && !fetch_done && !is_flush;
    wire        inb_a       = do_fetch && (row_a_ext < {1'b0, lat_N}) && (col_ext < {1'b0, lat_N});
    wire        inb_b       = do_fetch && (row_b_ext < {1'b0, lat_N}) && (col_ext < {1'b0, lat_N});
    // wire [13:0] base_addr_a = (row_a_ext[6:0] * lat_N) + {7'd0, col_ext[6:0]};
    // wire [13:0] base_addr_b = base_addr_a + {7'd0, lat_N};
    wire [11:0] base_addr_a = ({5'd0, row_a_ext[6:0]} * {5'd0, lat_N}) + {5'd0, col_ext[6:0]};
    wire [11:0] base_addr_b = base_addr_a + {5'd0, lat_N};

    assign img_rd0_en        = inb_a;
    // assign img_rd0_byte_addr = base_addr_a[11:0];
    assign img_rd0_byte_addr = base_addr_a;
    assign img_rd1_en        = inb_b;
    // assign img_rd1_byte_addr = base_addr_b[11:0];
    assign img_rd1_byte_addr = base_addr_b;

    // Kernel byte read on phase 0 when p_col >= 7 (meeting-cycle invariant)
    wire        w_req_valid  = do_fetch && (phase == 2'd0) && (p_col >= 5'd7);
    // wire [4:0]  w_col        = p_col - 5'd7;
    wire [3:0]  w_col        = p_col[3:0] - 4'd7;
    // wire [8:0]  kern_baddr   = (ki * lat_K) + {5'd0, w_col[3:0]};
    wire [7:0]  kern_baddr   = ({4'd0, ki} * {3'd0, lat_K}) + {4'd0, w_col};
    assign kern_rd_en        = w_req_valid;
    // assign kern_rd_byte_addr = kern_baddr[7:0];
    assign kern_rd_byte_addr = kern_baddr;

    // Systolic array + skew stepping
    wire        sa_compute_step = (state == S_COMPUTE) && (phase == 2'd0) && tick_ready;
    wire        sa_drain_shift  = (state == S_DRAIN) && drain_feeding && (drain_c == 3'd7);
    wire [7:0]  p6_cur          = inb_a_q ? img_rd0_byte_out : 8'd0;
    wire [7:0]  p7_cur          = inb_b_q ? img_rd1_byte_out : 8'd0;

    assign sa_clear_acc     = (state == S_TILE_CLEAR);
    assign skew_clear       = (state == S_TILE_CLEAR);
    assign skew_en          = sa_compute_step;
    assign sa_drain_en      = sa_drain_shift;
    assign sa_stall         = !(sa_compute_step || sa_drain_shift);
    assign sa_weight_in     = w_valid_latched ? w_latched : 8'd0;
    assign sa_mac_valid_in  = w_valid_latched;
    assign pix_skew_in_flat = {p7_cur, p6_cur, row_pix[5], row_pix[4],
                               row_pix[3], row_pix[2], row_pix[1], row_pix[0]};

    // Output stage & row-strip SRAM writes (discard boundary pixels >= O)
    assign os_in_valid      = (state == S_DRAIN) && drain_feeding;
    assign os_drain_col_sel = drain_c;

    wire [6:0] wr_glob_r    = {1'b0, tile_r} + {4'd0, dr_s3};
    wire [6:0] wr_glob_c    = {1'b0, tile_c} + {4'd0, dc_s3};
    assign out_wr_en        = (state == S_DRAIN) && os_out_valid &&
                              (wr_glob_r < {1'b0, lat_O}) && (wr_glob_c < {1'b0, lat_O});
    assign out_wr_row       = dr_s3;
    assign out_wr_col       = wr_glob_c[5:0];
    assign out_wr_byte      = os_pixel_out;

    // Row-strip SRAM reads -> out_packer
    wire [6:0] so_glob_r    = {1'b0, tile_r} + {4'd0, so_r};
    wire       so_last_row  = (so_r == 3'd7) || (so_glob_r == ({1'b0, lat_O} - 7'd1));
    wire       so_last_col  = (so_c == (lat_O - 6'd1));
    wire       so_last_job  = (so_glob_r == ({1'b0, lat_O} - 7'd1)) && so_last_col;

    assign out_rd_en        = (state == S_STREAM_OUT);
    assign out_rd_row       = so_r;
    assign out_rd_col       = so_c;
    assign pack_pix_valid   = (state == S_STREAM_OUT) && (so_phase == 1'b1);
    assign pack_pix_data    = out_rd_byte_out;
    assign pack_pix_last    = so_last_job;

    // Helper wires for config latching on start && ready
    // wire [9:0]  k_sq        = cfg_kernel_size * cfg_kernel_size;
    // wire [13:0] n_sq        = cfg_image_size * cfg_image_size;
    // wire [9:0]  k_words     = (k_sq + 10'd3) >> 2;
    // wire [13:0] n_words     = (n_sq + 14'd3) >> 2;
    // wire [6:0]  o_calc      = cfg_image_size - {2'b00, cfg_kernel_size} + 7'd1;
    wire [8:0]  k_sq    = {4'd0, cfg_kernel_size} * {4'd0, cfg_kernel_size};
    wire [12:0] n_sq    = {6'd0, cfg_image_size}  * {6'd0, cfg_image_size};
    wire [6:0]  k_words = k_sq[8:2]  + {6'd0,  |k_sq[1:0]};
    wire [10:0] n_words = n_sq[12:2] + {10'd0, |n_sq[1:0]};
    wire [5:0]  o_calc  = cfg_image_size[5:0] - {1'b0, cfg_kernel_size} + 6'd1;

    integer idx;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= S_IDLE;
            rst_done        <= 1'b0;
            lat_N           <= 7'd0; lat_K <= 5'd0; lat_O <= 6'd0;
            lat_scale       <= 8'd0; lat_shift <= 5'd0;
            kern_words_m1   <= 7'd0; img_words_m1 <= 11'd0; wr_cnt <= 11'd0;
            tile_r          <= 6'd0; tile_c <= 6'd0;
            phase           <= 2'd0; ki <= 4'd0; p_col <= 5'd0;
            is_flush        <= 1'b0; flush_cnt <= 3'd0;
            tick_ready      <= 1'b0; fetch_done <= 1'b0;
            inb_a_q         <= 1'b0; inb_b_q <= 1'b0;
            w_latched       <= 8'd0; w_valid_latched <= 1'b0; w_req_valid_q <= 1'b0;
            drain_r         <= 3'd0; drain_c <= 3'd0; drain_feeding <= 1'b0; drain_tail <= 2'd0;
            dr_s1           <= 3'd0; dr_s2 <= 3'd0; dc_s1 <= 3'd0; dc_s2 <= 3'd0;
            dr_s3 <= 3'd0; dc_s3 <= 3'd0;
            so_r            <= 3'd0; so_c <= 6'd0; so_phase <= 1'b0;
            for (idx = 0; idx < 6; idx = idx + 1) row_pix[idx] <= 8'd0;
        end else begin
            rst_done      <= 1'b1;
            // Default 1-cycle alignment captures
            inb_a_q       <= inb_a;
            inb_b_q       <= inb_b;
            w_req_valid_q <= w_req_valid;

            // Coordinate pipeline tracking output_stage (2 stages)
            dr_s1 <= drain_r; dc_s1 <= drain_c;
            dr_s2 <= dr_s1;   dc_s2 <= dc_s1;
            dr_s3 <= dr_s2;   dc_s3 <= dc_s2;

            case (state)
                S_IDLE: begin
                    if (start && rst_done) begin
                        lat_N         <= cfg_image_size;
                        lat_K         <= cfg_kernel_size;
                        lat_O         <= o_calc;
                        lat_scale     <= cfg_scale;
                        lat_shift     <= cfg_shift;
                        kern_words_m1 <= k_words - 7'd1;
                        img_words_m1  <= n_words - 11'd1;
                        wr_cnt        <= 11'd0;
                        tile_r        <= 6'd0;
                        tile_c        <= 6'd0;
                        state         <= S_LOAD_KERN;
                    end
                end

                S_LOAD_KERN: begin
                    if (in_valid) begin
                        if (wr_cnt == {4'd0, kern_words_m1}) begin
                            wr_cnt <= 11'd0;
                            state  <= S_LOAD_IMG;
                        end else begin
                            wr_cnt <= wr_cnt + 11'd1;
                        end
                    end
                end

                S_LOAD_IMG: begin
                    if (in_valid) begin
                        if (wr_cnt == img_words_m1) begin
                            wr_cnt <= 11'd0;
                            state  <= S_TILE_CLEAR;
                        end else begin
                            wr_cnt <= wr_cnt + 11'd1;
                        end
                    end
                end

                S_TILE_CLEAR: begin
                    phase           <= 2'd0;
                    ki              <= 4'd0;
                    p_col           <= 5'd0;
                    is_flush        <= 1'b0;
                    flush_cnt       <= 3'd0;
                    tick_ready      <= 1'b0;
                    fetch_done      <= 1'b0;
                    w_valid_latched <= 1'b0;
                    state           <= S_COMPUTE;
                end

                S_COMPUTE: begin
                    // Capture SRAM read responses 1 cycle after request
                    if (phase == 2'd1) begin
                        row_pix[0]      <= inb_a_q ? img_rd0_byte_out : 8'd0;
                        row_pix[1]      <= inb_b_q ? img_rd1_byte_out : 8'd0;
                        w_latched       <= kern_rd_byte_out;
                        w_valid_latched <= w_req_valid_q;
                    end else if (phase == 2'd2) begin
                        row_pix[2]      <= inb_a_q ? img_rd0_byte_out : 8'd0;
                        row_pix[3]      <= inb_b_q ? img_rd1_byte_out : 8'd0;
                    end else if (phase == 2'd3) begin
                        row_pix[4]      <= inb_a_q ? img_rd0_byte_out : 8'd0;
                        row_pix[5]      <= inb_b_q ? img_rd1_byte_out : 8'd0;
                    end

                    if (phase == 2'd0 && fetch_done) begin
                        // Final flush tick stepped on this clock edge -> enter drain
                        drain_r       <= 3'd7;
                        drain_c       <= 3'd0;
                        drain_feeding <= 1'b1;
                        drain_tail    <= 2'd0;
                        state         <= S_DRAIN;
                    end else if (phase == 2'd3) begin
                        phase      <= 2'd0;
                        tick_ready <= 1'b1;
                        if (!is_flush) begin
                            if (p_col == (lat_K + 5'd6)) begin
                                p_col <= 5'd0;
                                if ({1'b0, ki} == (lat_K - 5'd1)) begin
                                    is_flush  <= 1'b1;
                                    flush_cnt <= 3'd0;
                                end else begin
                                    ki <= ki + 4'd1;
                                end
                            end else begin
                                p_col <= p_col + 5'd1;
                            end
                        end else begin
                            if (flush_cnt == 3'd6)
                                fetch_done <= 1'b1;
                            else
                                flush_cnt  <= flush_cnt + 3'd1;
                        end
                    end else begin
                        phase <= phase + 2'd1;
                    end
                end

                S_DRAIN: begin
                    if (drain_feeding) begin
                        if (drain_c == 3'd7) begin
                            drain_c <= 3'd0;
                            if (drain_r == 3'd0) begin
                                drain_feeding <= 1'b0;
                                drain_tail    <= 2'd3;
                            end else begin
                                drain_r <= drain_r - 3'd1;
                            end
                        end else begin
                            drain_c <= drain_c + 3'd1;
                        end
                    end else if (drain_tail != 2'd0) begin
                        drain_tail <= drain_tail - 2'd1;
                    end else begin
                        // Tile finished: advance horizontally or stream completed 8-row strip
                        if (({1'b0, tile_c} + 7'd8) < {1'b0, lat_O}) begin
                            tile_c <= tile_c + 6'd8;
                            state  <= S_TILE_CLEAR;
                        end else begin
                            so_r     <= 3'd0;
                            so_c     <= 6'd0;
                            so_phase <= 1'b0;
                            state    <= S_STREAM_OUT;
                        end
                    end
                end

                S_STREAM_OUT: begin
                    if (so_phase == 1'b0) begin
                        so_phase <= 1'b1;
                    end else if (pack_pix_ready) begin
                        so_phase <= 1'b0;
                        if (so_last_col) begin
                            so_c <= 6'd0;
                            if (so_last_row) begin
                                if (({1'b0, tile_r} + 7'd8) < {1'b0, lat_O}) begin
                                    tile_r <= tile_r + 6'd8;
                                    tile_c <= 6'd0;
                                    state  <= S_TILE_CLEAR;
                                end else begin
                                    state  <= S_WAIT_IO;
                                end
                            end else begin
                                so_r <= so_r + 3'd1;
                            end
                        end else begin
                            so_c <= so_c + 6'd1;
                        end
                    end
                end

                S_WAIT_IO: begin
                    // Wait until skid_buffer is completely drained (strict TB done rule)
                    if (!skid_m_valid && skid_s_ready)
                        state <= S_DONE;
                end

                S_DONE: begin
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end
endmodule