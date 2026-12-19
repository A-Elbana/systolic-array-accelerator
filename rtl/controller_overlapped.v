// controller_overlapped.v - Job control, input side, array feeder and schedule,
// overlapped-jobs version (bonus).  Same as controller.v, except the job FSM:
//   - a job leaves S_RUN when its last pixel is written into the output ring
//     (ring_last_wr), not when its last word is sent; its schedule, array and
//     output stage are empty from then on, and the output ring sends the rest;
//   - done comes from the output ring (one pulse per job, in job order).
// Level B: acceptance and schedule start are separate events.
//   accept: a job is accepted once the input side has taken the previous job's last
//     row (ready = rst_done && !pend_v && !in_kern && !in_img).  The job's
//     configuration goes to the pending set (p*), and the input loader (kernel into
//     the kernel bank of the job, rows into absolute ring slots) starts at once, while
//     the previous job may still run its schedule.
//   sstart: the pending job becomes the schedule job when the schedule is empty
//     (state == S_IDLE) and the output ring has room.  The pending set is promoted to
//     the schedule set (lat_*, ...); the trackers, streams, feed, weight loader and
//     partial-sum flags are cleared here, not at accept.
//   At most three jobs are in flight: the oldest sends its words from the ring, the
//   next one runs its schedule, the third one is loading or waiting to start.
//
// Schedule (all times in "steps": clock cycles in which the schedule advances,
// i.e. adv = 1; a stall holds every step-based register):
//   - Steps alternate odd/even (ph = 1 on odd steps).  A job starts on an odd step.
//   - Stream B0 (row 0, problem B) delivers one pixel per odd step; it defines the
//     slot count sig.  Stream A_r (row r, problem A) delivers one pixel per even step
//     once sig >= 4r + 4, i.e. 8r + 7 steps after B0.  Row r's problem-B pixels are
//     row r-1's problem-A pixels one step later (feed[r] <= feed[r-1] on odd steps).
//   - Sums enter the chain: problem B on odd steps (identity latched from tracker
//     A0), problem A on even steps (tracker A1).  They leave 64 steps later:
//     problem B on odd steps (identity latched from tracker A8), problem A on even
//     steps (tracker A9).  Trackers A8 and A9 feed no pixels.
// With these offsets the sum of output (row, x) meets pixel (row + i, x + j) in the
// PE that holds W[i][j] (docs/design.md, "Timing of the chain").
//
// SRAM ports:
//   u_sram_img port 0: B0 > A0 > A7 > shadow-weight reads > kernel/image writes
//   u_sram_img port 1: A1 > A2 > ... > A6
// All A streams reach a word boundary in the same step and each needs one word per
// 8 cycles; six streams on port 1 are served within 7 cycles, in time.
//   u_sram_kp  port 0: partial-sum writes / output-ring writes (never together)
//   u_sram_kp  port 1: partial-sum reads (B > A) > output-ring reads

module controller_overlapped (
    input  wire        clk,
    input  wire        rst_n,

    // Configuration and job control
    input  wire [6:0]  cfg_image_size,
    input  wire [4:0]  cfg_kernel_size,
    input  wire [7:0]  cfg_scale,
    input  wire [4:0]  cfg_shift,
    input  wire        start,
    output wire        ready,
    output wire        done,

    output reg  [7:0]  lat_scale,
    output reg  [4:0]  lat_shift,
    output reg  [5:0]  lat_o,
    output reg  [11:0] total_pix,
    output reg  [9:0]  total_words,
    output wire        job_clr,         // job accepted (clears the output side)
    output wire [5:0]  job_o,           // O of the job being accepted

    // Input stream
    input  wire [31:0] in_data,
    input  wire        in_valid,
    output wire        in_ready,

    // Image + kernel SRAM
    output wire        img_p0_en,
    output wire        img_p0_we,
    output wire [8:0]  img_p0_addr,
    output wire [31:0] img_p0_wdata,
    input  wire [31:0] img_p0_rdata,
    output wire        img_p1_en,
    output wire [8:0]  img_p1_addr,
    input  wire [31:0] img_p1_rdata,

    // Partial-sum + output SRAM
    output wire        kp_p0_we,
    output wire [3:0]  kp_p0_mask,
    output wire [7:0]  kp_p0_addr,
    output wire [31:0] kp_p0_wdata,
    output wire        kp_p1_en,
    output wire [7:0]  kp_p1_addr,
    input  wire [31:0] kp_p1_rdata,

    // Systolic array
    output wire        sa_stall,
    output reg         sa_sh_shift,
    output reg  [63:0] sa_sh_top,
    output wire        sa_tok_in,
    output wire [23:0] sa_sum_in,
    output wire [63:0] sa_feed,
    input  wire [23:0] sa_sum_out,

    // Output stage
    output wire        os_stall,
    output wire        os_in_valid,
    output wire        os_in_psum,
    output wire [23:0] os_acc_in,
    output wire [8:0]  os_meta_in,      // {problem, m[5:0], row_end, job_last}
    input  wire        os_psum_valid,
    input  wire [23:0] os_psum_data,
    input  wire [8:0]  os_meta_s1,

    // Output ring
    output wire        ring_take,       // the schedule advances this cycle
    input  wire        ring_full_stall,
    input  wire        ring_wr_en,
    input  wire [3:0]  ring_wr_mask,
    input  wire [7:0]  ring_wr_addr,
    input  wire [31:0] ring_wr_data,
    input  wire        ring_rd_req,
    input  wire [7:0]  ring_rd_addr,
    output wire        ring_rd_gnt,
    input  wire        ring_last_wr,    // the job's last pixel is written into the ring
    input  wire        ring_room,       // the ring can take a new job
    input  wire        ring_done        // the ring has sent the oldest job's last word
);
    // =========================================================================
    // Job FSM and configuration
    // =========================================================================
    localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1;

    reg [1:0] state;            // schedule state
    reg       rst_done;
    reg       pend_v;           // a job is accepted and has not started its schedule
    reg       ld_is_sched;      // the loader's job is the schedule job
    reg       ld_bank;          // kernel bank of the loader's job
    reg [4:0] s_sbase;          // ring slot of row 0 of the schedule job
    reg [7:0] s_abs0;           // absolute row number of row 0 of the schedule job
    reg       s_bank;           // kernel bank of the schedule job
    // Pending set (captured at accept, promoted at sstart)
    reg [6:0]  pn;
    reg [4:0]  pk;
    reg [5:0]  po;
    reg [7:0]  psc;
    reg [4:0]  psh;
    reg        ptwo;
    reg [5:0]  pl0, pl1;
    reg [4:0]  plast;
    reg [11:0] ptpix;
    reg [9:0]  ptwords;
    reg [4:0]  psbase;
    reg [7:0]  pabs0;
    reg        pbank;

    reg [6:0]  lat_n;
    reg [4:0]  lat_k;
    reg        two_tiles;       // K > 8: four 8 x 8 kernel tiles
    reg [5:0]  lm1_0, lm1_1;    // pass length - 1 (tile column 0 / 1)
    reg [4:0]  last_pair;

    wire   run     = (state == S_RUN);
    assign ready   = rst_done && !pend_v && !in_kern && !in_img;
    assign done    = ring_done;
    wire   accept  = ready && start;
    wire   sstart  = pend_v && !run && ring_room;
    assign job_clr = sstart;
    assign job_o   = po;

    // Values derived from the configuration when a job is accepted
    wire [6:0]  c_o      = cfg_image_size - {2'd0, cfg_kernel_size} + 7'd1;  // 1..63
    wire [11:0] c_opix   = c_o[5:0] * c_o[5:0];
    wire [12:0] c_opix3  = {1'b0, c_opix} + 13'd3;
    wire [9:0]  c_ksq    = cfg_kernel_size * cfg_kernel_size;
    wire [9:0]  c_ksq3   = c_ksq + 10'd3;
    wire [13:0] c_nsq    = cfg_image_size * cfg_image_size;
    wire [13:0] c_nsq3   = c_nsq + 14'd3;
    wire        c_two    = (cfg_kernel_size > 5'd8);
    // Pass lengths (docs/design.md, "Pass length"):
    //   K <= 8: L = N.
    //   K >  8: L0 = max(O + 7, 41), L1 = max(N - 8, O + 4, 41).
    wire [6:0]  c_l0m1_a = (c_o + 7'd6 > 7'd40) ? c_o + 7'd6 : 7'd40;
    wire [6:0]  c_n9     = cfg_image_size - 7'd9;
    wire [6:0]  c_o3     = c_o + 7'd3;
    wire [6:0]  c_l1m1_b = (c_n9 > c_o3) ? c_n9 : c_o3;
    wire [6:0]  c_l1m1_a = (c_l1m1_b > 7'd40) ? c_l1m1_b : 7'd40;
    wire [6:0]  c_nm1    = cfg_image_size - 7'd1;

    // =========================================================================
    // Input side: word aligner, kernel and image rows into u_sram_img
    // =========================================================================
    reg [55:0] align_buf;
    reg [2:0]  align_cnt;       // bytes held in align_buf (0..7)
    reg [10:0] rem_words;       // input words left in the current part
    reg        in_kern;         // loading the kernel
    reg        in_img;          // loading the image
    reg [6:0]  ld_row;          // row being written
    reg [6:0]  ld_col;          // column of the next byte of that row
    reg [4:0]  ld_slot;         // ring slot of ld_row (absolute row mod 24)
    reg [7:0]  ld_abs;          // absolute number of ld_row (mod 256)
    reg [6:0]  img_rows;        // image rows of the loader's job completely written
    reg        kern_ld;         // the loader's kernel is completely written
    reg [10:0] iwords_q;        // image words of the job

    wire       in_loading  = in_kern || in_img;
    wire [6:0] row_len     = in_kern ? {2'd0, pk} : pn;
    wire [6:0] row_rem     = row_len - ld_col;
    wire [2:0] need_bytes  = (row_rem >= 7'd4) ? 3'd4 : row_rem[2:0];

    // Image rows may be written while they do not overwrite a row still in use.
    //   - Rows of the schedule job: the slowest stream (A7) is in pair p_a7 and needs
    //     rows >= 2 * p_a7 of that job, absolute row s_abs0 + 2 * p_a7; a row is free
    //     when it is less than 24 rows above that.
    //   - Rows of a job that has not started: its own rows 0.. are all still needed,
    //     so it may not run more than 24 rows ahead (ld_row < 24).
    wire [4:0] p_a7;
    wire       done_a7;
    wire [7:0] need_abs  = s_abs0 + {2'd0, p_a7, 1'b0};
    wire [7:0] ahead_a7  = ld_abs - need_abs;           // negative: not above the need
    wire       ok_sched  = !run || done_a7 || ahead_a7[7] || (ahead_a7[6:0] < 7'd24);
    wire       ok_self   = ld_is_sched || (ld_row < 7'd24);
    wire       img_space = ok_sched && ok_self;

    wire       p0_free;         // no read on u_sram_img port 0 this cycle
    wire       can_emit = in_loading && (align_cnt >= need_bytes) &&
                          (in_kern || img_space);
    wire       emit_word = can_emit && p0_free;
    wire [2:0] cnt_after_em = emit_word ? (align_cnt - need_bytes) : align_cnt;
    wire       can_accept   = in_loading && (rem_words != 11'd0) &&
                              (cnt_after_em <= 3'd3);

    assign in_ready = can_accept;
    wire   take_in  = can_accept && in_valid;

    reg [31:0] aligned_word;    // bytes of the row, unused upper bytes 0
    always @(*) begin
        case (need_bytes)
            3'd1:    aligned_word = {24'd0, align_buf[7:0]};
            3'd2:    aligned_word = {16'd0, align_buf[15:0]};
            3'd3:    aligned_word = {8'd0,  align_buf[23:0]};
            default: aligned_word = align_buf[31:0];
        endcase
    end

    wire [55:0] shifted_buf = emit_word ? (align_buf >> {need_bytes, 3'b000}) : align_buf;
    wire [55:0] next_buf    = take_in ? (shifted_buf | ({24'd0, in_data} << {cnt_after_em, 3'b000}))
                                      : shifted_buf;
    wire [2:0]  next_cnt    = take_in ? (cnt_after_em + 3'd4) : cnt_after_em;

    wire [8:0] wr_addr = in_kern ? {2'b11, ld_bank, ld_row[3:0], ld_col[3:2]}
                                 : {ld_slot, ld_col[5:2]};
    wire       row_last_word = (ld_col + {4'd0, need_bytes} >= row_len);

    // =========================================================================
    // Schedule: step parity, slot count and trackers
    // =========================================================================
    reg        ph;              // 1 = odd step
    reg [5:0]  sig;             // B0 slots delivered (saturates at 63)
    wire       stall;
    wire       adv = run && !stall;

    // Tracker B0
    wire [4:0] p_b0, np_b0;
    wire [1:0] kt_b0, nkt_b0;
    wire [5:0] n_b0, lm1_b0;
    wire       done_b0, ndone_b0;

    pass_tracker u_trk_b0 (
        .clk(clk), .rst_n(rst_n), .clr(sstart), .adv(adv && ph),
        .two_tiles(two_tiles), .lm1_0(lm1_0), .lm1_1(lm1_1), .last_pair(last_pair),
        .p(p_b0), .kt(kt_b0), .n(n_b0), .done(done_b0),
        .lm1(lm1_b0), .np(np_b0), .nkt(nkt_b0), .ndone(ndone_b0));

    // Trackers A0..A9 (A0..A7 feed rows 0..7; A8, A9 mark the chain exit)
    wire [49:0] tp;     // [5r +: 5]
    wire [19:0] tkt;    // [2r +: 2]
    wire [59:0] tn;     // [6r +: 6]
    wire [9:0]  tdone;
    wire [59:0] tlm1;
    wire [49:0] tnp;
    wire [19:0] tnkt;
    wire [9:0]  tndone;
    wire [9:0]  act_a;  // tracker r is running (sig >= 4r + 4)

    genvar r;
    generate
        for (r = 0; r < 10; r = r + 1) begin : g_trk
            assign act_a[r] = (sig >= (4 * r + 4));
            pass_tracker u_trk (
                .clk(clk), .rst_n(rst_n), .clr(sstart), .adv(adv && !ph && act_a[r]),
                .two_tiles(two_tiles), .lm1_0(lm1_0), .lm1_1(lm1_1), .last_pair(last_pair),
                .p(tp[5*r +: 5]), .kt(tkt[2*r +: 2]), .n(tn[6*r +: 6]), .done(tdone[r]),
                .lm1(tlm1[6*r +: 6]), .np(tnp[5*r +: 5]), .nkt(tnkt[2*r +: 2]),
                .ndone(tndone[r]));
        end
    endgenerate

    assign p_a7    = tp[35 +: 5];
    assign done_a7 = tdone[7];

    // Fields of trackers A0 (next B entry), A1 (next A entry), A8 and A9 (exits)
    wire [4:0] p_a0 = tp[0 +: 5],   p_a1 = tp[5 +: 5],   p_a8 = tp[40 +: 5],  p_a9 = tp[45 +: 5];
    wire [1:0] kt_a0 = tkt[0 +: 2], kt_a1 = tkt[2 +: 2], kt_a8 = tkt[16 +: 2], kt_a9 = tkt[18 +: 2];
    wire [5:0] n_a0 = tn[0 +: 6],   n_a1 = tn[6 +: 6],   n_a8 = tn[48 +: 6],  n_a9 = tn[54 +: 6];

    // =========================================================================
    // Pixel streams and image SRAM port arbitration
    // =========================================================================
    // Rows of the schedule job in the ring: all of them unless it is still loading
    wire [6:0]  sch_rows = ld_is_sched ? img_rows : 7'd127;
    wire        kern_ok  = !ld_is_sched || kern_ld;
    wire        req_b0, starve_b0;
    wire [8:0]  addr_b0;
    wire [7:0]  pix_b0;
    wire [7:0]  req_a, starve_a;
    wire [71:0] addr_a;         // [9r +: 9]
    wire [63:0] pix_a;          // [8r +: 8]
    reg  [7:0]  gnt_a;
    wire        gnt_b0 = req_b0;

    pix_stream_overlapped #(.ROWOFS(7'd0), .WROW(5'd0)) u_str_b0 (
        .clk(clk), .rst_n(rst_n), .clr(sstart),
        .cfg_n(lat_n), .cfg_k(lat_k), .rows_loaded(sch_rows), .sbase(s_sbase),
        .p(p_b0), .kt(kt_b0), .n(n_b0), .done(done_b0),
        .lm1(lm1_b0), .np(np_b0), .nkt(nkt_b0), .ndone(ndone_b0),
        .rd_req(req_b0), .rd_addr(addr_b0), .rd_gnt(gnt_b0), .rd_data(img_p0_rdata),
        .active(run && ph), .consume(adv && ph),
        .pix(pix_b0), .starve(starve_b0));

    // Stream A_r reads image row 2p + 1 + r (+ 8 for tile row 1), kernel row r (+ 8)
    localparam [55:0] STR_ROW  = {7'd8, 7'd7, 7'd6, 7'd5, 7'd4, 7'd3, 7'd2, 7'd1};
    localparam [39:0] STR_WROW = {5'd7, 5'd6, 5'd5, 5'd4, 5'd3, 5'd2, 5'd1, 5'd0};

    generate
        for (r = 0; r < 8; r = r + 1) begin : g_str
            wire [31:0] rdata = (r == 0 || r == 7) ? img_p0_rdata : img_p1_rdata;
            pix_stream_overlapped #(.ROWOFS(STR_ROW[7*r +: 7]), .WROW(STR_WROW[5*r +: 5])) u_str (
                .clk(clk), .rst_n(rst_n), .clr(sstart),
                .cfg_n(lat_n), .cfg_k(lat_k), .rows_loaded(sch_rows), .sbase(s_sbase),
                .p(tp[5*r +: 5]), .kt(tkt[2*r +: 2]), .n(tn[6*r +: 6]), .done(tdone[r]),
                .lm1(tlm1[6*r +: 6]), .np(tnp[5*r +: 5]), .nkt(tnkt[2*r +: 2]),
                .ndone(tndone[r]),
                .rd_req(req_a[r]), .rd_addr(addr_a[9*r +: 9]), .rd_gnt(gnt_a[r]),
                .rd_data(rdata),
                .active(run && !ph && act_a[r]), .consume(adv && !ph && act_a[r]),
                .pix(pix_a[8*r +: 8]), .starve(starve_a[r]));
        end
    endgenerate

    // Shadow-weight loader request (defined below)
    wire       sh_req;
    wire [8:0] sh_addr;

    // Port 0: B0 > A0 > A7 > shadow loader > writes
    wire gnt_sh = sh_req && !req_b0 && !req_a[0] && !req_a[7];
    assign p0_free = !req_b0 && !req_a[0] && !req_a[7] && !sh_req;

    // Port 1: A1 > A2 > ... > A6
    reg [8:0] p1_addr;
    integer i;
    always @(*) begin
        gnt_a    = 8'd0;
        gnt_a[0] = req_a[0] && !req_b0;
        gnt_a[7] = req_a[7] && !req_b0 && !req_a[0];
        p1_addr  = 9'd0;
        for (i = 6; i >= 1; i = i - 1) begin
            if (req_a[i]) p1_addr = addr_a[9*i +: 9];
        end
        for (i = 1; i < 7; i = i + 1) begin
            gnt_a[i] = req_a[i] && ((req_a & ((8'd1 << i) - 8'd2)) == 8'd0);
        end
    end

    assign img_p0_en    = req_b0 || req_a[0] || req_a[7] || sh_req || emit_word;
    assign img_p0_we    = emit_word;
    assign img_p0_addr  = req_b0   ? addr_b0 :
                          req_a[0] ? addr_a[8:0] :
                          req_a[7] ? addr_a[71:63] :
                          sh_req   ? sh_addr : wr_addr;
    assign img_p0_wdata = aligned_word;
    assign img_p1_en    = |req_a[6:1];
    assign img_p1_addr  = p1_addr;

    // =========================================================================
    // Feed registers (pixels entering the array edges)
    // =========================================================================
    reg [7:0] feed [0:7];
    assign sa_feed = {feed[7], feed[6], feed[5], feed[4], feed[3], feed[2], feed[1], feed[0]};

    // =========================================================================
    // Partial sums of kernels larger than 8 x 8
    // =========================================================================
    // A sum needs the stored partial sum when its pass is not the first tile and its
    // output exists.  Problem B rows (2p) always exist; problem A rows (2p+1) only
    // when 2p + 1 < O.
    wire need_b_key = two_tiles && (kt_a0 != 2'd0) && !tdone[0] && (n_a0 < lat_o);
    wire need_a_key = two_tiles && (kt_a1 != 2'd0) && !tdone[1] && (n_a1 < lat_o) &&
                      ({1'b0, p_a1, 1'b1} < {1'b0, lat_o});

    reg        psb_v, psb_infl, psa_v, psa_infl;
    reg [23:0] psb_d, psa_d;
    reg        entb_need;       // the B entry of the next odd step needs a partial sum

    wire ent_a_need = act_a[1] && need_a_key;      // A entry this (even) step
    wire cons_b = adv &&  ph && entb_need;
    wire cons_a = adv && !ph && ent_a_need;

    // The partial sum is read one step ahead into psb_d / psa_d, and the chain entry
    // takes it only from those registers (the SRAM output is valid only after the
    // falling edge, so it never feeds the PE adder directly).
    //   B: tracker A0 holds the slot of the next B entry from the odd step before
    //      it, so the read is issued in that odd step (as the previous value is
    //      consumed).
    //   A: tracker A1 reaches the slot of the next A entry only at the end of the
    //      even step before, so the read is issued in that even step for A1's next
    //      slot.  A read that misses this (arbitration) is issued late and the entry
    //      waits one cycle.
    wire       a1_wrap = (n_a1 == tlm1[6 +: 6]);
    wire [5:0] n_a1n   = a1_wrap ? 6'd0 : n_a1 + 6'd1;
    wire [1:0] kt_a1n  = a1_wrap ? tnkt[2 +: 2] : kt_a1;
    wire [4:0] p_a1n   = a1_wrap ? tnp[5 +: 5] : p_a1;
    wire       d_a1n   = tdone[1] || (a1_wrap && tndone[1]);
    wire need_a_next = two_tiles && (kt_a1n != 2'd0) && !d_a1n && (n_a1n < lat_o) &&
                       ({1'b0, p_a1n, 1'b1} < {1'b0, lat_o});
    wire a1_moves = adv && !ph && act_a[1];

    wire req_psb = run && need_b_key && !psb_infl && (!psb_v || cons_b);
    wire req_psa = run && !psa_infl &&
                   (a1_moves ? (need_a_next && (!psa_v || cons_a)) : (need_a_key && !psa_v));

    wire gnt_psb = req_psb;
    wire gnt_psa = req_psa && !req_psb;
    assign ring_rd_gnt = ring_rd_req && !req_psb && !req_psa;

    assign kp_p1_en   = req_psb || req_psa || ring_rd_req;
    assign kp_p1_addr = req_psb ? {1'b0, n_a0, 1'b0} :
                        req_psa ? {1'b0, (a1_moves ? n_a1n : n_a1), 1'b1} : ring_rd_addr;

    // =========================================================================
    // Weight-switch token and shadow-weight loader
    // =========================================================================
    reg       sh_ready;         // shadow weights hold the next tile
    reg       sh_act;           // loading
    reg [2:0] sh_step;          // 0..7: row 7 - sh_step is loaded
    reg [1:0] sh_kt;            // tile being loaded
    reg       sh_once;          // K <= 8: the only load of the job is done
    reg [1:0] sh_issued;        // reads issued for the current row (lo, hi)
    reg       sh_infl_lo, sh_infl_hi;
    reg [31:0] sh_lo;
    reg [6:0] tok_age;          // steps since the last token (saturates at 64)
    reg       sh_last;          // the last row shift of a load is under way

    // Token: one step before the first B sum of a pass that needs new weights
    // (every pass when K > 8, the first pass of the job otherwise).
    wire tok_due = !ph && act_a[0] && !tdone[0] && (n_a0 == 6'd0) &&
                   (two_tiles || ((p_a0 == 5'd0) && (kt_a0 == 2'd0)));

    wire [4:0] sh_rt   = 5'd7 - {2'd0, sh_step};            // target array row
    wire [4:0] sh_krow = {sh_kt[1], 3'd0} + sh_rt;          // kernel row
    wire       sh_row_ok = (sh_krow < lat_k);
    assign sh_req  = sh_act && sh_row_ok && (sh_issued != 2'd2);
    assign sh_addr = {2'b11, s_bank, sh_krow[3:0], sh_kt[0], sh_issued[0]};

    wire sh_start = run && kern_ok && !sh_ready && !sh_act && !sh_last && tok_age[6] &&
                    (two_tiles || !sh_once);
    wire sh_row_done = sh_act && (!sh_row_ok || sh_infl_hi);

    // Bytes of the loaded kernel-row segment, masked to the kernel width.
    // Even target rows hold W[i][8kc + 7 - c] in column c, odd ones W[i][8kc + c].
    wire [63:0] sh_seg = {img_p0_rdata, sh_lo};
    reg  [63:0] sh_top_next;
    reg  [2:0]  sh_j;
    reg  [4:0]  sh_kcol;
    integer c;
    always @(*) begin
        for (c = 0; c < 8; c = c + 1) begin
            sh_j    = sh_rt[0] ? c[2:0] : 3'd7 - c[2:0];
            sh_kcol = {1'b0, sh_kt[0], 3'd0} + {2'd0, sh_j};
            sh_top_next[8*c +: 8] = (sh_row_ok && (sh_kcol < lat_k)) ? sh_seg[8*sh_j +: 8] : 8'd0;
        end
    end

    // =========================================================================
    // Chain entry and exit
    // =========================================================================
    // Problem B enters on odd steps (identity latched from A0 one step earlier),
    // problem A on even steps (identity from A1).
    assign sa_tok_in = tok_due;
    assign sa_sum_in = ph ? (entb_need ? psb_d : 24'd0)
                          : (ent_a_need ? psa_d : 24'd0);
    assign sa_stall  = !adv;

    // Exits: problem B on odd steps (latched from A8), problem A on even steps (A9)
    reg        exb_v, exb_final, exb_rowend, exb_last;
    reg [5:0]  exb_m;

    wire last_a8 = !two_tiles || (kt_a8 == 2'd3);
    wire last_a9 = !two_tiles || (kt_a9 == 2'd3);
    wire [5:0] o_m1 = lat_o - 6'd1;
    wire exa_v   = act_a[9] && !tdone[9] && (n_a9 < lat_o) &&
                   ({1'b0, p_a9, 1'b1} < {1'b0, lat_o});
    wire exa_end = (n_a9 == o_m1);
    wire exa_last = last_a9 && ({1'b0, p_a9, 1'b1} == {1'b0, o_m1}) && exa_end;

    assign os_stall    = !adv;
    assign os_in_valid = ph ? exb_v : exa_v;
    assign os_in_psum  = ph ? !exb_final : !last_a9;
    assign os_acc_in   = sa_sum_out;
    assign os_meta_in  = ph ? {1'b0, exb_m, exb_rowend, exb_last}
                            : {1'b1, n_a9, exa_end, exa_last};

    // Partial-sum write-back (stage 1 of the output stage) or output-ring write
    wire psum_wr = os_psum_valid && adv;
    assign kp_p0_we    = psum_wr || ring_wr_en;
    assign kp_p0_mask  = psum_wr ? 4'hF : ring_wr_mask;
    assign kp_p0_addr  = psum_wr ? {1'b0, os_meta_s1[7:2], os_meta_s1[8]} : ring_wr_addr;
    assign kp_p0_wdata = psum_wr ? {8'd0, os_psum_data} : ring_wr_data;
    assign ring_take   = adv;

    // =========================================================================
    // Stall: the schedule waits for pixels, weights, partial sums or ring space
    // =========================================================================
    wire stall_starve = ph ? starve_b0 : (|starve_a);
    wire stall_tok    = tok_due && !sh_ready;
    wire stall_psb    =  ph && entb_need  && !psb_v;
    wire stall_psa    = !ph && ent_a_need && !psa_v;
    assign stall = stall_starve || stall_tok || stall_psb || stall_psa || ring_full_stall;

    // =========================================================================
    // Sequential logic
    // =========================================================================
    integer k;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            rst_done   <= 1'b0;
            pend_v     <= 1'b0;
            ld_is_sched <= 1'b0;
            ld_bank    <= 1'b1;     // the first job uses bank 0 (toggled at accept)
            s_sbase    <= 5'd0;
            s_abs0     <= 8'd0;
            s_bank     <= 1'b0;
            pn <= 7'd0;  pk <= 5'd0;  po <= 6'd0;  psc <= 8'd0;  psh <= 5'd0;
            ptwo <= 1'b0;  pl0 <= 6'd0;  pl1 <= 6'd0;  plast <= 5'd0;
            ptpix <= 12'd0;  ptwords <= 10'd0;  psbase <= 5'd0;  pabs0 <= 8'd0;
            pbank <= 1'b0;
            ld_abs     <= 8'd0;
            kern_ld    <= 1'b0;
            lat_n      <= 7'd0;
            lat_k      <= 5'd0;
            lat_o      <= 6'd0;
            lat_scale  <= 8'd0;
            lat_shift  <= 5'd0;
            two_tiles  <= 1'b0;
            lm1_0      <= 6'd0;
            lm1_1      <= 6'd0;
            last_pair  <= 5'd0;
            total_pix  <= 12'd0;
            total_words <= 10'd0;
            iwords_q   <= 11'd0;
            align_buf  <= 56'd0;
            align_cnt  <= 3'd0;
            rem_words  <= 11'd0;
            in_kern    <= 1'b0;
            in_img     <= 1'b0;
            ld_row     <= 7'd0;
            ld_col     <= 7'd0;
            ld_slot    <= 5'd0;
            img_rows   <= 7'd0;
            ph         <= 1'b1;
            sig        <= 6'd0;
            for (k = 0; k < 8; k = k + 1) feed[k] <= 8'd0;
            psb_v      <= 1'b0;
            psb_infl   <= 1'b0;
            psb_d      <= 24'd0;
            psa_v      <= 1'b0;
            psa_infl   <= 1'b0;
            psa_d      <= 24'd0;
            entb_need  <= 1'b0;
            sh_ready   <= 1'b0;
            sh_act     <= 1'b0;
            sh_step    <= 3'd0;
            sh_kt      <= 2'd0;
            sh_once    <= 1'b0;
            sh_issued  <= 2'd0;
            sh_infl_lo <= 1'b0;
            sh_infl_hi <= 1'b0;
            sh_lo      <= 32'd0;
            sa_sh_shift <= 1'b0;
            sa_sh_top  <= 64'd0;
            tok_age    <= 7'd64;
            sh_last    <= 1'b0;
            exb_v      <= 1'b0;
            exb_final  <= 1'b0;
            exb_rowend <= 1'b0;
            exb_last   <= 1'b0;
            exb_m      <= 6'd0;
        end else begin
            rst_done <= 1'b1;

            // ---------------- Job FSM ----------------
            // accept: the loader (input side) takes the job; configuration pending
            if (accept) begin
                pn         <= cfg_image_size;
                pk         <= cfg_kernel_size;
                po         <= c_o[5:0];
                psc        <= cfg_scale;
                psh        <= cfg_shift;
                ptwo       <= c_two;
                pl0        <= c_two ? c_l0m1_a[5:0] : c_nm1[5:0];
                pl1        <= c_two ? c_l1m1_a[5:0] : c_nm1[5:0];
                plast      <= c_o[5:1] - {4'd0, ~c_o[0]};    // ceil(O/2) - 1
                ptpix      <= c_opix;
                ptwords    <= c_opix3[11:2];
                psbase     <= ld_slot;
                pabs0      <= ld_abs;
                ld_bank    <= !ld_bank;
                pbank      <= !ld_bank;
                pend_v     <= 1'b1;
                ld_is_sched <= 1'b0;
                iwords_q   <= c_nsq3[12:2];
                align_buf  <= 56'd0;
                align_cnt  <= 3'd0;
                rem_words  <= {3'd0, c_ksq3[9:2]};
                in_kern    <= 1'b1;
                in_img     <= 1'b0;
                kern_ld    <= 1'b0;
                ld_row     <= 7'd0;
                ld_col     <= 7'd0;
                img_rows   <= 7'd0;
            end
            // sstart: the pending job becomes the schedule job
            if (sstart) begin
                lat_n      <= pn;
                lat_k      <= pk;
                lat_o      <= po;
                lat_scale  <= psc;
                lat_shift  <= psh;
                two_tiles  <= ptwo;
                lm1_0      <= pl0;
                lm1_1      <= pl1;
                last_pair  <= plast;
                total_pix  <= ptpix;
                total_words <= ptwords;
                s_sbase    <= psbase;
                s_abs0     <= pabs0;
                s_bank     <= pbank;
                pend_v     <= 1'b0;
                ld_is_sched <= 1'b1;
                ph         <= 1'b1;
                sig        <= 6'd0;
                for (k = 0; k < 8; k = k + 1) feed[k] <= 8'd0;
                entb_need  <= 1'b0;
                exb_v      <= 1'b0;
                state      <= S_RUN;
            end else if (state == S_RUN && ring_last_wr) begin
                state      <= S_IDLE;
            end

            // ---------------- Input aligner ----------------
            begin
                if (emit_word || take_in) begin
                    align_buf <= next_buf;
                    align_cnt <= next_cnt;
                end
                if (take_in)
                    rem_words <= rem_words - 11'd1;
                if (emit_word) begin
                    if (row_last_word) begin
                        ld_col <= 7'd0;
                        if (in_kern) begin
                            if (ld_row + 7'd1 == {2'd0, pk}) begin
                                // Kernel complete; the image starts on a new word
                                in_kern   <= 1'b0;
                                in_img    <= 1'b1;
                                kern_ld   <= 1'b1;
                                ld_row    <= 7'd0;
                                align_buf <= 56'd0;
                                align_cnt <= 3'd0;
                                rem_words <= iwords_q;
                            end else begin
                                ld_row <= ld_row + 7'd1;
                            end
                        end else begin
                            ld_row   <= ld_row + 7'd1;
                            ld_abs   <= ld_abs + 8'd1;
                            ld_slot  <= (ld_slot == 5'd23) ? 5'd0 : ld_slot + 5'd1;
                            img_rows <= ld_row + 7'd1;
                            if (ld_row + 7'd1 == pn)
                                in_img <= 1'b0;
                        end
                    end else begin
                        ld_col <= ld_col + 7'd4;
                    end
                end
            end

            // ---------------- Schedule ----------------
            if (adv) begin
                ph <= !ph;
                if (ph) begin
                    // Odd step: B0 delivers; rows 1..7 take row r-1's A pixel
                    sig     <= (sig == 6'd63) ? sig : sig + 6'd1;
                    feed[0] <= pix_b0;
                    for (k = 1; k < 8; k = k + 1) feed[k] <= feed[k-1];
                end else begin
                    // Even step: A0..A7 deliver
                    for (k = 0; k < 8; k = k + 1)
                        feed[k] <= act_a[k] ? pix_a[8*k +: 8] : 8'd0;
                    // Identity of the B sum entering / leaving at the next odd step
                    entb_need  <= act_a[0] && need_b_key;
                    exb_v      <= act_a[8] && !tdone[8] && (n_a8 < lat_o);
                    exb_final  <= last_a8;
                    exb_m      <= n_a8;
                    exb_rowend <= (n_a8 == o_m1);
                    exb_last   <= last_a8 && ({1'b0, p_a8, 1'b0} == {1'b0, o_m1}) && (n_a8 == o_m1);
                end
            end

            // ---------------- Partial-sum fetch ----------------
            psb_infl <= gnt_psb;
            if (cons_b)
                psb_v <= 1'b0;
            else if (psb_infl) begin
                psb_v <= 1'b1;
                psb_d <= kp_p1_rdata[23:0];
            end
            psa_infl <= gnt_psa;
            if (cons_a)
                psa_v <= 1'b0;
            else if (psa_infl) begin
                psa_v <= 1'b1;
                psa_d <= kp_p1_rdata[23:0];
            end
            if (sstart) begin
                psb_v <= 1'b0;  psb_infl <= 1'b0;
                psa_v <= 1'b0;  psa_infl <= 1'b0;
            end

            // ---------------- Token and shadow loader ----------------
            if (adv && tok_due) begin
                sh_ready <= 1'b0;
                tok_age  <= 7'd0;
            end else if (adv && !tok_age[6]) begin
                tok_age <= tok_age + 7'd1;
            end

            sa_sh_shift <= 1'b0;
            sh_infl_lo  <= gnt_sh && (sh_issued == 2'd0);
            sh_infl_hi  <= gnt_sh && (sh_issued == 2'd1);
            if (gnt_sh)
                sh_issued <= sh_issued + 2'd1;
            if (sh_infl_lo)
                sh_lo <= img_p0_rdata;

            if (sh_start) begin
                sh_act    <= 1'b1;
                sh_step   <= 3'd0;
                sh_issued <= 2'd0;
            end else if (sh_row_done) begin
                // Push one row of weights into the top of the shadow chain
                sa_sh_shift <= 1'b1;
                sa_sh_top   <= sh_top_next;
                sh_issued   <= 2'd0;
                sh_step     <= sh_step + 3'd1;
                if (sh_step == 3'd7) begin
                    sh_act  <= 1'b0;
                    sh_last <= 1'b1;
                    sh_once <= 1'b1;
                    sh_kt   <= two_tiles ? sh_kt + 2'd1 : 2'd0;
                end
            end
            // sa_sh_shift of the last row is high this cycle: ready from the next one
            if (sh_last) begin
                sh_last  <= 1'b0;
                sh_ready <= 1'b1;
            end
            // A new job drops any load still under way: after the last pass of a job
            // the loader prefetches the next tile from the old kernel, and that load
            // must not finish into the new job (this block comes last, so it wins).
            if (sstart) begin
                sh_ready    <= 1'b0;
                sh_act      <= 1'b0;
                sh_last     <= 1'b0;
                sh_kt       <= 2'd0;
                sh_once     <= 1'b0;
                sh_step     <= 3'd0;
                sh_issued   <= 2'd0;
                sh_infl_lo  <= 1'b0;
                sh_infl_hi  <= 1'b0;
                sa_sh_shift <= 1'b0;
                tok_age     <= 7'd64;
            end
        end
    end
    // Unused bits: upper bits of values known to be small, tracker outputs that the
    // exit trackers do not need, metadata bits not used by the partial-sum writes.
    wire _unused_ok = &{1'b0, c_opix3[12], c_opix3[1:0], c_ksq3[1:0], c_nsq3[13],
                        c_nsq3[1:0], c_l0m1_a[6], c_l1m1_a[6], c_nm1[6],
                        tlm1[59:48], tnp[49:40], tnkt[19:16], tndone[9:8],
                        kp_p1_rdata[31:24], os_meta_s1[1:0]};
endmodule
