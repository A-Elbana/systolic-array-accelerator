// controller.v - job sequencer of conv_accel (base design: next job only after done)
//
// States: IDLE -> LOAD_K -> LOAD_I -> (PASS -> DRAIN) x O -> FINISH -> IDLE.
//   IDLE   ready = 1; on start && ready: latch N, K, M, s and pulse job_clear.
//   LOAD_K in_ready = 1; ceil(K*K/4) kernel words -> kernel SRAM words 0..
//   LOAD_I in_ready = 1; ceil(N*N/4) image words  -> image SRAM words 0..
//   PASS   one output row y (docs/superpowers/specs/2026-12-14-controller-top-design.md §5.3).
//          Clock c = -2 .. K*P+6, P = 4*ceil((K+7)/4). Sub-phases:
//            PRE  c = -2, -1            (clear_acc on c = -1)
//            MAIN c = 0 .. K*P-1       kernel row i, column t = 0..P-1; MAC when 7 <= t < 7+K
//            TAIL c = K*P .. K*P+6     last weights travel down to PE row 7
//          The feeder runs on its own counter f = c+2 for the whole pass:
//            lane X: array row f mod 4,     word m   = f/4  (valid while m < K*P/4)
//            lane Y: array row f mod 4 + 4, word m-1        (valid while 0 <= m-1 < K*P/4)
//            word m of array row r: byte (y+i)*N + x + 8*(7-r), i = m/(P/4), x = 4*(m mod P/4)
//   DRAIN  ceil(O/4) groups of 4 output columns (spec §5.4). Group g = columns 4g..4g+3 =
//          array columns 4*(g mod 2)..+3 after g/2 drain_en pulses. A group is taken when
//          os_stall = 0; drain_en pulses with every taken odd group.
//   FINISH wait for the job's last output word to transfer, then done (1 clock), then IDLE.
//
// Address arithmetic uses running sums (no multipliers): ybase = y*N, rowbase = (y+i)*N,
// kbase = i*K. The only products are K*K and N*N (byte counts of the load), computed from
// cfg_* and registered once per job on the accept edge, so they are off every per-clock path.

module controller (
    input  wire        clk,
    input  wire        rst_n,

    // Job interface
    input  wire [6:0]  cfg_image_size,  // N
    input  wire [4:0]  cfg_kernel_size, // K
    input  wire [7:0]  cfg_scale,       // M
    input  wire [4:0]  cfg_shift,       // s
    input  wire        start,
    output reg         ready,
    output reg         done,
    input  wire        in_valid,
    output wire        in_ready,
    input  wire        out_last_xfer,   // the job's last output word transfers on this edge

    // Per-job
    output wire        job_clear,       // 1 on the accept edge
    output reg  [7:0]  m_q,             // latched M, s for the output stages
    output reg  [4:0]  s_q,

    // mem_subsys: loading
    output wire        kern_wr_en,
    output reg  [5:0]  kern_wr_waddr,
    output wire        img_wr_en,
    output reg  [9:0]  img_wr_waddr,

    // mem_subsys: feeder and kernel reads
    output wire        feed_x_en,
    output wire [2:0]  feed_x_row,
    output wire [11:0] feed_x_baddr,
    output wire        feed_y_en,
    output wire [2:0]  feed_y_row,
    output wire [11:0] feed_y_baddr,
    output wire        kern_rd_en,
    output wire [7:0]  kern_rd_baddr,

    // systolic_array
    output reg         mac_valid,       // registered: they reach every top-row PE / every PE
    output reg         clear_acc,
    output wire        drain_en,

    // Output lanes
    output wire [3:0]  grp_valid,       // lane in_valid bits of the group offered (0 = none)
    output wire        grp_half,        // 0: array columns 0..3, 1: columns 4..7
    output wire        grp_last,        // the group holds the job's last output pixel
    input  wire        os_stall         // output stages stalled: the group is not taken
);

    localparam [2:0] S_IDLE   = 3'd0,
                     S_LOAD_K = 3'd1,
                     S_LOAD_I = 3'd2,
                     S_PASS   = 3'd3,
                     S_DRAIN  = 3'd4,
                     S_FINISH = 3'd5,
                     S_DONE   = 3'd6;

    localparam [1:0] PH_PRE  = 2'd0,
                     PH_MAIN = 2'd1,
                     PH_TAIL = 2'd2;

    reg [2:0] state;

    // ------------------------------------------------------------------ latched config
    reg [6:0] n_q;
    reg [4:0] k_q;

    // Per-job values, registered on the accept edge from the job's config and constant during
    // the job. Every width is exact (no truncation, no unused bits), so lint checks all of it.
    reg [6:0]  o_m1;            // O - 1 = N - K (1..62)
    reg [2:0]  pw;              // P/4 = ceil((K+7)/4) (3..6)
    reg [8:0]  kk;              // K*K (4..256): kernel bytes
    reg [12:0] nn;              // N*N (256..4096): image bytes

    wire [8:0]  cfg_kk = {4'd0, cfg_kernel_size} * {4'd0, cfg_kernel_size};
    wire [12:0] cfg_nn = {6'd0, cfg_image_size} * {6'd0, cfg_image_size};
    wire [2:0]  cfg_pw = (cfg_kernel_size <= 5'd5)  ? 3'd3 :
                         (cfg_kernel_size <= 5'd9)  ? 3'd4 :
                         (cfg_kernel_size <= 5'd13) ? 3'd5 : 3'd6;

    // The word being written is the last one when the bytes written so far, including it,
    // reach K*K (kernel) or N*N (image).
    wire kw_is_last = ({1'b0, kern_wr_waddr, 2'b00} + 9'd4) >= kk;
    wire iw_is_last = ({1'b0, img_wr_waddr, 2'b00} + 13'd4) >= nn;

    // ------------------------------------------------------------------ handshakes
    wire accept = (state == S_IDLE) && ready && start;
    assign job_clear = accept;

    assign in_ready   = (state == S_LOAD_K) || (state == S_LOAD_I);
    assign kern_wr_en = (state == S_LOAD_K) && in_valid;
    assign img_wr_en  = (state == S_LOAD_I) && in_valid;

    // ------------------------------------------------------------------ pass counters
    reg [1:0]  phase;
    reg [4:0]  krow;            // kernel row i (MAIN)
    reg [4:0]  kcol;            // column t within the row, 0..P-1 (MAIN); TAIL counter
    reg [7:0]  kbase;           // i*K
    reg [5:0]  y;               // output row of this pass
    reg [11:0] ybase;           // y*N

    // feeder: word m = f/4, slot p = f mod 4
    reg [1:0]  fslot;
    reg [12:0] fb;              // (y+i)*N + x for word m
    reg [12:0] frow;            // (y+i)*N for word m
    reg [2:0]  fw;              // m mod P/4
    reg [4:0]  fi;              // i of word m
    reg [11:0] fb_prev;         // the same for word m-1 (low 12 bits)
    reg        fprev_v;         // word m-1 exists and is inside the run

    wire in_pass = (state == S_PASS);
    wire fx_v    = (fi < k_q);                              // word m inside the run

    assign feed_x_en    = in_pass && fx_v;
    assign feed_x_row   = {1'b0, fslot};
    assign feed_x_baddr = fb[11:0] + {6'd0, 3'd7 - {1'b0, fslot}, 3'd0};      // + 8*(7-p)
    assign feed_y_en    = in_pass && fprev_v;
    assign feed_y_row   = {1'b1, fslot};
    assign feed_y_baddr = fb_prev + {6'd0, 3'd3 - {1'b0, fslot}, 3'd0}; // + 8*(3-p)

    wire main = in_pass && (phase == PH_MAIN);
    // mac_valid and clear_acc are registered (see the always block below): their early
    // versions are true one clock before, i.e. at kcol 6..K+5 in MAIN and at kcol 0 in PRE.
    wire mac_valid_early = main && (kcol >= 5'd6) && (kcol < k_q + 5'd6);
    // Weight of clock c+2: one clock of SRAM read, one clock in the top-level weight register.
    assign kern_rd_en    = main && (kcol >= 5'd5) && (kcol < k_q + 5'd5);
    assign kern_rd_baddr = kbase + {3'd0, kcol} - 8'd5;
    wire clear_acc_early = in_pass && (phase == PH_PRE) && (kcol == 5'd0);

    // ------------------------------------------------------------------ drain
    reg [5:0] gcol;             // 4*g: first output column of the group
    wire [6:0] grem = o_m1 + 7'd1 - {1'b0, gcol};  // columns left: O - 4g (>= 1)
    wire in_drain   = (state == S_DRAIN);

    assign grp_valid = !in_drain       ? 4'b0000 :
                       (grem >= 7'd4)  ? 4'b1111 :
                       (grem == 7'd3)  ? 4'b0111 :
                       (grem == 7'd2)  ? 4'b0011 : 4'b0001;
    assign grp_half  = gcol[2];
    wire grp_end     = (grem <= 7'd4);                      // last group of this pass
    assign grp_last  = in_drain && grp_end && ({1'b0, y} == o_m1);
    wire taken       = in_drain && !os_stall;
    assign drain_en  = taken && gcol[2];

    // ------------------------------------------------------------------ sequencing
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            ready <= 1'b0;
            done  <= 1'b0;
            mac_valid <= 1'b0; clear_acc <= 1'b0;
            n_q <= 7'd0; k_q <= 5'd0; m_q <= 8'd0; s_q <= 5'd0;
            o_m1 <= 7'd0; pw <= 3'd3; kk <= 9'd0; nn <= 13'd0;
            kern_wr_waddr <= 6'd0; img_wr_waddr <= 10'd0;
            phase <= PH_PRE; krow <= 5'd0; kcol <= 5'd0; kbase <= 8'd0;
            y <= 6'd0; ybase <= 12'd0;
            fslot <= 2'd0; fb <= 13'd0; frow <= 13'd0; fw <= 3'd0; fi <= 5'd0;
            fb_prev <= 12'd0; fprev_v <= 1'b0;
            gcol <= 6'd0;
        end else begin
            done <= 1'b0;
            mac_valid <= mac_valid_early;
            clear_acc <= clear_acc_early;
            case (state)
            S_IDLE: begin
                if (accept) begin
                    ready <= 1'b0;
                    n_q <= cfg_image_size; k_q <= cfg_kernel_size;
                    m_q <= cfg_scale;      s_q <= cfg_shift;
                    o_m1 <= cfg_image_size - {2'b00, cfg_kernel_size};
                    pw <= cfg_pw; kk <= cfg_kk; nn <= cfg_nn;
                    kern_wr_waddr <= 6'd0; img_wr_waddr <= 10'd0;
                    y <= 6'd0; ybase <= 12'd0;
                    state <= S_LOAD_K;
                end else
                    ready <= 1'b1;
            end

            S_LOAD_K: if (in_valid) begin
                kern_wr_waddr <= kern_wr_waddr + 6'd1;
                if (kw_is_last) state <= S_LOAD_I;
            end

            S_LOAD_I: if (in_valid) begin
                img_wr_waddr <= img_wr_waddr + 10'd1;
                if (iw_is_last) begin
                    state <= S_PASS;
                    start_pass(12'd0);
                end
            end

            S_PASS: begin
                // feeder: advance the word after slot 3
                fslot <= fslot + 2'd1;
                if (fslot == 2'd3) begin
                    fb_prev <= fb[11:0];
                    fprev_v <= fx_v;
                    if (fw == pw - 3'd1) begin
                        fw   <= 3'd0;
                        fi   <= fi + 5'd1;
                        frow <= frow + {6'd0, n_q};
                        fb   <= frow + {6'd0, n_q};
                    end else begin
                        fw <= fw + 3'd1;
                        fb <= fb + 13'd4;
                    end
                end
                // compute schedule
                case (phase)
                PH_PRE: begin
                    if (kcol == 5'd1) begin
                        phase <= PH_MAIN; kcol <= 5'd0;
                    end else
                        kcol <= kcol + 5'd1;
                end
                PH_MAIN: begin
                    if (kcol == {pw, 2'b00} - 5'd1) begin
                        kcol  <= 5'd0;
                        kbase <= kbase + {3'd0, k_q};
                        if (krow == k_q - 5'd1) phase <= PH_TAIL;
                        else                    krow  <= krow + 5'd1;
                    end else
                        kcol <= kcol + 5'd1;
                end
                default: begin                                // PH_TAIL: 7 clocks
                    if (kcol == 5'd6) begin
                        state <= S_DRAIN;
                        gcol  <= 6'd0;
                    end else
                        kcol <= kcol + 5'd1;
                end
                endcase
            end

            S_DRAIN: if (taken) begin
                if (grp_end) begin
                    if ({1'b0, y} == o_m1)
                        state <= S_FINISH;
                    else begin
                        y     <= y + 6'd1;
                        ybase <= ybase + {5'd0, n_q};
                        state <= S_PASS;
                        start_pass(ybase + {5'd0, n_q});
                    end
                end else
                    gcol <= gcol + 6'd4;
            end

            S_FINISH: if (out_last_xfer) begin
                done  <= 1'b1;
                state <= S_DONE;
            end

            default: begin                                    // S_DONE: done is high now
                ready <= 1'b1;
                state <= S_IDLE;
            end
            endcase
        end
    end

    // Resets the pass counters for the pass whose row base is yb = y*N.
    task start_pass;
        input [11:0] yb;
        begin
            phase <= PH_PRE; krow <= 5'd0; kcol <= 5'd0; kbase <= 8'd0;
            fslot <= 2'd0; fw <= 3'd0; fi <= 5'd0;
            fb <= {1'b0, yb}; frow <= {1'b0, yb};
            fb_prev <= 12'd0; fprev_v <= 1'b0;
        end
    endtask

endmodule
