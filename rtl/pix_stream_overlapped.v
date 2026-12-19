// pix_stream_overlapped.v - One pixel stream of the array feeder
//
// A stream delivers one pixel per slot (every second cycle) for one row of the
// array, following its own pass_tracker.  In pass (p, kt) slot n it delivers
//     image row  R   = 2p + ROWOFS + 8*kr
//     image col  col = 8*kc + n
// and 0 where the weight row (WROW + 8*kr), R or col is outside the kernel/image.
//
// Words come from the image SRAM ring.  The stream keeps the word in use (cur, its
// last three bytes) and prefetches the next one (nxt): a read is requested as soon
// as nxt is free, and the returned word is captured in the next cycle, whether or
// not the array is stalled.  If a word is still missing when it is needed, the
// stream raises starve and the controller holds the whole schedule.
// Flip-flops: 24 + 32 + 2 = 58.

module pix_stream_overlapped #(
    parameter [6:0] ROWOFS = 7'd0,         // image row of the stream in pair 0, tile row 0
    parameter [4:0] WROW   = 5'd0          // kernel row of the stream in tile row 0
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        clr,         // job accepted

    // Job configuration
    input  wire [6:0]  cfg_n,       // N
    input  wire [4:0]  cfg_k,       // K
    input  wire [6:0]  rows_loaded, // image rows of the job already in the SRAM ring
    input  wire [4:0]  sbase,       // ring slot of row 0 of the job

    // Tracker of this stream
    input  wire [4:0]  p,
    input  wire [1:0]  kt,
    input  wire [5:0]  n,
    input  wire        done,
    input  wire [5:0]  lm1,
    input  wire [4:0]  np,
    input  wire [1:0]  nkt,
    input  wire        ndone,

    // SRAM read port (shared; the controller arbitrates)
    output wire        rd_req,
    output wire [8:0]  rd_addr,
    input  wire        rd_gnt,
    input  wire [31:0] rd_data,     // valid the cycle after the grant

    // Pixel delivery
    input  wire        active,      // the stream would consume a slot this cycle
    input  wire        consume,     // it does (active and the schedule advances)
    output wire [7:0]  pix,
    output wire        starve       // active, pixel needed, word not yet here
);
    localparam [6:0] ROW0  = ROWOFS;
    localparam [4:0] WROW0 = WROW;

    // ---------------- Pixel needed at the current position ----------------------
    wire [6:0] row_now = {1'b0, p, 1'b0} + ROW0 + {3'd0, kt[1], 3'd0};
    wire [6:0] col_now = {3'd0, kt[0], 3'd0} + {1'b0, n};
    wire [4:0] wrow_now = WROW0 + {1'b0, kt[1], 3'd0};
    wire need_now = !done && (wrow_now < cfg_k) && (row_now < cfg_n) && (col_now < cfg_n);

    // ---------------- Word to prefetch -------------------------------------------
    // At a word boundary (n % 4 == 0) the word of slot n itself; otherwise the word
    // of the next boundary, which may be the first word of the next pass.
    wire [6:0] nb       = {1'b0, n[5:2], 2'b00} + 7'd4;     // next boundary
    wire       at_bnd   = (n[1:0] == 2'b00);
    wire       same_ps  = at_bnd || (nb <= {1'b0, lm1});
    wire [4:0] t_p      = same_ps ? p   : np;
    wire [1:0] t_kt     = same_ps ? kt  : nkt;
    wire [5:0] t_n      = at_bnd ? n : (same_ps ? nb[5:0] : 6'd0);
    wire       t_done   = done || (!same_ps && ndone);

    wire [6:0] t_row  = {1'b0, t_p, 1'b0} + ROW0 + {3'd0, t_kt[1], 3'd0};
    wire [6:0] t_col  = {3'd0, t_kt[0], 3'd0} + {1'b0, t_n};
    wire [4:0] t_wrow = WROW0 + {1'b0, t_kt[1], 3'd0};
    wire       t_need = !t_done && (t_wrow < cfg_k) && (t_row < cfg_n) && (t_col < cfg_n);

    // Ring slot of the row: (sbase + t_row) mod 24 (t_row < 96, sbase < 24)
    wire [6:0] t_slot0 = (t_row >= 7'd72) ? t_row - 7'd72 :
                         (t_row >= 7'd48) ? t_row - 7'd48 :
                         (t_row >= 7'd24) ? t_row - 7'd24 : t_row;
    wire [6:0] t_slot1 = t_slot0 + {2'd0, sbase};
    wire [6:0] t_slot  = (t_slot1 >= 7'd24) ? t_slot1 - 7'd24 : t_slot1;
    wire [3:0] t_word = t_col[5:2];

    // ---------------- Word buffers ----------------------------------------------
    reg [23:0] cur;         // bytes 1..3 of the word in use
    reg [31:0] nxt;         // prefetched word
    reg        nxt_v;
    reg        infl;        // read granted last cycle

    assign rd_req  = !nxt_v && !infl && t_need && (t_row < rows_loaded);
    assign rd_addr = {t_slot[4:0], t_word};

    wire take_word = consume && need_now && at_bnd;

    assign starve = active && need_now && at_bnd && !nxt_v;

    assign pix = !need_now ? 8'd0 :
                 at_bnd    ? nxt[7:0] :
                 (n[1:0] == 2'd1) ? cur[7:0] :
                 (n[1:0] == 2'd2) ? cur[15:8] : cur[23:16];

    wire _unused_ok = &{1'b0, t_slot[6:5]};     // t_slot < 24

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur   <= 24'd0;
            nxt   <= 32'd0;
            nxt_v <= 1'b0;
            infl  <= 1'b0;
        end else if (clr) begin
            nxt_v <= 1'b0;
            infl  <= 1'b0;
        end else begin
            infl <= rd_req && rd_gnt;
            if (infl) begin
                nxt   <= rd_data;
                nxt_v <= 1'b1;
            end else if (take_word) begin
                cur   <= nxt[31:8];
                nxt_v <= 1'b0;
            end
        end
    end
endmodule
