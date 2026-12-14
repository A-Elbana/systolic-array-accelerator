// mem_subsys.v - Sky130 OpenRAM memory subsystem + array pixel feeder
// Macros: u_img_sram0, u_img_sram1 (2 x 2 KB image), u_kern_sram (1 KB kernel). Total 5 KB.
//
// No output SRAM: the array computes ONE WHOLE OUTPUT ROW per pass (PE(r,c) computes output
// column 8*(7-r)+c), so draining it yields that row already in row-major order and the sums go
// straight to the output stage. See docs/mem_subsys_explained.md section 6, which also explains
// how to go back to 8x8 tiles + a 1 KB output reorder SRAM (u_out_sram) if ever needed.
//
// ---------------------------------------------------------------------------------------------
// IMAGE STORAGE
//   The image is stored exactly as it arrives: word w (pixels 4w..4w+3, first pixel in [7:0])
//   goes to bank w[0] (even words -> u_img_sram0, odd words -> u_img_sram1) at address w[9:1].
//   So two neighbouring words are ALWAYS in different banks.
//
// PIXEL FEEDER (how the array gets its 8 pixels per clock)
//   Each array row r has a 32-bit register row_q[r]. Its low byte drives the array's right
//   edge for that row (row_pixels[8r +: 8]). Every clock the register shifts right by one
//   byte, so one load supplies 4 consecutive pixels over 4 clocks.
//
//   Two feed lanes, X and Y, can each load one row per clock with the 4 pixels that start at
//   ANY byte address (aligned or not):
//     cycle c   : feed_x_en = 1, feed_x_row = r, feed_x_baddr = b   (request)
//     cycle c+1 : the SRAMs return the data
//     edge  c+1 : row_q[r] <= {pixel b+3, pixel b+2, pixel b+1, pixel b}
//     cycle c+2 : row r presents pixel b; c+3: b+1; c+4: b+2; c+5: b+3
//   If b is not a multiple of 4, the 4 pixels straddle words q = b/4 and q+1. Those are in
//   different banks, so lane X reads both through port 0 of the two banks and lane Y through
//   port 1: two unaligned loads per clock with no conflict. Aligned loads read one word only.
//
//   Turn-taking schedule (done by the controller): rows p and p+4 are loaded on clocks where
//   (clock mod 4) selects p. Then every row is loaded once every 4 clocks, and row r's loads
//   come one clock after row r-1's, which produces the systolic skew with no skew registers.
//
//   Addresses for one pass (output row y), P = 4*ceil((K+7)/4) pixels per kernel row:
//     word m of array row r covers kernel row i = m / (P/4), columns x = 4*(m mod (P/4)) .. +3
//     feed byte address = (y + i)*N + 8*(7-r) + x
//
//   Rules for the controller:
//     - No feeding while img_wr_en = 1 (port 0 is busy writing).
//     - Lanes X and Y must not load the same row in the same clock (lane X would win).
//     - The feeder never stalls: once requested, data is loaded on the next edge. This is
//       required because the PDK SRAM models drive dout to X one edge after a read.
//       So the array must not be stalled while it is being fed.
//     - A row that is not reloaded keeps shifting and presents zeros.
// ---------------------------------------------------------------------------------------------

module mem_subsys (
    input  wire        clk,
    input  wire        rst_n,           // Async active-low reset (power-up only)
    input  wire        job_clear,       // 1 = clear per-job state on (start && ready)

    // Image write (one 32-bit input word per clock while loading)
    input  wire        img_wr_en,       // 1 = write img_wr_data to word img_wr_waddr
    input  wire [9:0]  img_wr_waddr,    // Word address 0..1023 (bit[0] selects the bank)
    input  wire [31:0] img_wr_data,

    // Pixel feeder: two load lanes
    input  wire        feed_x_en,       // 1 = load row feed_x_row (data arrives 1 clock later)
    input  wire [2:0]  feed_x_row,      // Array row 0..7 to load
    input  wire [11:0] feed_x_baddr,    // Byte address of the first of 4 pixels (any alignment)
    input  wire        feed_y_en,
    input  wire [2:0]  feed_y_row,
    input  wire [11:0] feed_y_baddr,
    output wire [63:0] row_pixels,      // Array right edge: row r pixel in [8r +: 8]

    // Kernel SRAM interface (1 KB u_kern_sram: 256x32)
    input  wire        kern_wr_en,      // 1 = 32-bit word write on Port 0
    input  wire [5:0]  kern_wr_waddr,   // Word address 0..63
    input  wire [31:0] kern_wr_data,

    input  wire        kern_rd_en,      // 1 = byte read on Port 1
    input  wire [7:0]  kern_rd_baddr,   // Arbitrary byte address 0..255
    output wire [7:0]  kern_rd_data     // Valid 1 cycle after kern_rd_en (capture it then)
);

    // =========================================================================================
    // Feed lane address decode: word q = baddr/4 (in bank q[0]) and, if unaligned, word q+1
    // (in the other bank). Port 0 of both banks serves lane X, port 1 serves lane Y.
    // =========================================================================================
    wire       x_go     = feed_x_en && !img_wr_en;
    wire [9:0] x_q      = feed_x_baddr[11:2];
    wire       x_two    = (feed_x_baddr[1:0] != 2'd0); // unaligned: needs word q+1 too
    wire       x_lo_b   = x_q[0];                    // bank holding word q
    // Bank b reads word q if q is in bank b, else word q+1
    wire       x_rd_b0  = x_go && (!x_lo_b || x_two);
    wire       x_rd_b1  = x_go && ( x_lo_b || x_two);
    // Address of word q+1 inside its bank is (q+1)/2 = q[9:1] + q[0] (wraps past the image end)
    wire [8:0] x_next   = x_q[9:1] + {8'd0, x_q[0]};
    wire [8:0] x_addr_b0 = (!x_lo_b) ? x_q[9:1] : x_next;
    wire [8:0] x_addr_b1 = ( x_lo_b) ? x_q[9:1] : x_next;

    wire       y_go     = feed_y_en && !img_wr_en;
    wire [9:0] y_q      = feed_y_baddr[11:2];
    wire       y_two    = (feed_y_baddr[1:0] != 2'd0);
    wire       y_lo_b   = y_q[0];
    wire       y_rd_b0  = y_go && (!y_lo_b || y_two);
    wire       y_rd_b1  = y_go && ( y_lo_b || y_two);
    wire [8:0] y_next   = y_q[9:1] + {8'd0, y_q[0]};
    wire [8:0] y_addr_b0 = (!y_lo_b) ? y_q[9:1] : y_next;
    wire [8:0] y_addr_b1 = ( y_lo_b) ? y_q[9:1] : y_next;

    // =========================================================================================
    // Image SRAMs (2 x 2 KB). csb/web are active-LOW, wmask is active-HIGH.
    // Port 0: write during image load, lane X read otherwise. Port 1: lane Y read.
    // =========================================================================================
    wire        b0_wr = img_wr_en && !img_wr_waddr[0];
    wire        b1_wr = img_wr_en &&  img_wr_waddr[0];
    wire [31:0] b0_dout0, b0_dout1, b1_dout0, b1_dout1;

    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram0 (
        .clk0   (clk),
        .csb0   (!(b0_wr || x_rd_b0)),
        .web0   (!b0_wr),
        .wmask0 (4'b1111),
        .addr0  (b0_wr ? img_wr_waddr[9:1] : x_addr_b0),
        .din0   (img_wr_data),
        .dout0  (b0_dout0),
        .clk1   (clk),
        .csb1   (!y_rd_b0),
        .addr1  (y_addr_b0),
        .dout1  (b0_dout1)
    );

    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram1 (
        .clk0   (clk),
        .csb0   (!(b1_wr || x_rd_b1)),
        .web0   (!b1_wr),
        .wmask0 (4'b1111),
        .addr0  (b1_wr ? img_wr_waddr[9:1] : x_addr_b1),
        .din0   (img_wr_data),
        .dout0  (b1_dout0),
        .clk1   (clk),
        .csb1   (!y_rd_b1),
        .addr1  (y_addr_b1),
        .dout1  (b1_dout1)
    );

    // =========================================================================================
    // Request pipeline: remember, for the edge when the data arrives, which row to load,
    // the byte offset, and which bank held the low word.
    // =========================================================================================
    reg       x_v_q, y_v_q;
    reg [2:0] x_row_q, y_row_q;
    reg [1:0] x_off_q, y_off_q;
    reg       x_lo_b_q, y_lo_b_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            x_v_q <= 1'b0; x_row_q <= 3'd0; x_off_q <= 2'd0; x_lo_b_q <= 1'b0;
            y_v_q <= 1'b0; y_row_q <= 3'd0; y_off_q <= 2'd0; y_lo_b_q <= 1'b0;
        end else begin
            x_v_q    <= x_go;
            x_row_q  <= feed_x_row;
            x_off_q  <= feed_x_baddr[1:0];
            x_lo_b_q <= x_lo_b;
            y_v_q    <= y_go;
            y_row_q  <= feed_y_row;
            y_off_q  <= feed_y_baddr[1:0];
            y_lo_b_q <= y_lo_b;
        end
    end

    // Assemble the 4 pixels starting at byte `offset` of word q (lo), continuing into
    // word q+1 (hi). For offset 0 only lo is used (hi was not read and is X in simulation).
    wire [31:0] x_lo   = x_lo_b_q ? b1_dout0 : b0_dout0;
    wire [23:0] x_hi   = x_lo_b_q ? b0_dout0[23:0] : b1_dout0[23:0];  // at most 3 bytes needed
    wire [31:0] x_word = (x_off_q == 2'd0) ? x_lo :
                         (x_off_q == 2'd1) ? {x_hi[7:0],  x_lo[31:8]}  :
                         (x_off_q == 2'd2) ? {x_hi[15:0], x_lo[31:16]} :
                                             {x_hi[23:0], x_lo[31:24]};

    wire [31:0] y_lo   = y_lo_b_q ? b1_dout1 : b0_dout1;
    wire [23:0] y_hi   = y_lo_b_q ? b0_dout1[23:0] : b1_dout1[23:0];
    wire [31:0] y_word = (y_off_q == 2'd0) ? y_lo :
                         (y_off_q == 2'd1) ? {y_hi[7:0],  y_lo[31:8]}  :
                         (y_off_q == 2'd2) ? {y_hi[15:0], y_lo[31:16]} :
                                             {y_hi[23:0], y_lo[31:24]};

    // =========================================================================================
    // 8 row registers (8 x 32 = 256 FFs): load, or shift one pixel out per clock
    // =========================================================================================
    genvar r;
    generate
        for (r = 0; r < 8; r = r + 1) begin : g_row
            reg [31:0] row_q;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    row_q <= 32'd0;
                else if (job_clear)
                    row_q <= 32'd0;
                else if (x_v_q && x_row_q == r)
                    row_q <= x_word;
                else if (y_v_q && y_row_q == r)
                    row_q <= y_word;
                else
                    row_q <= {8'd0, row_q[31:8]};   // next pixel
            end
            assign row_pixels[8*r +: 8] = row_q[7:0];
        end
    endgenerate

    // =========================================================================================
    // Kernel SRAM (1 KB: 256x32). Weights written as words, read one byte per clock.
    // =========================================================================================
    wire        kern_csb0  = !kern_wr_en;
    wire        kern_web0  = !kern_wr_en;
    wire [7:0]  kern_addr0 = {2'b00, kern_wr_waddr};
    wire        kern_csb1  = !kern_rd_en;
    wire [7:0]  kern_addr1 = {2'b00, kern_rd_baddr[7:2]};
    wire [31:0] kern_dout0_unused;
    wire [31:0] kern_dout1;

    sky130_sram_1kbyte_1rw1r_32x256_8 u_kern_sram (
        .clk0   (clk),
        .csb0   (kern_csb0),
        .web0   (kern_web0),
        .wmask0 (4'b1111),
        .addr0  (kern_addr0),
        .din0   (kern_wr_data),
        .dout0  (kern_dout0_unused),
        .clk1   (clk),
        .csb1   (kern_csb1),
        .addr1  (kern_addr1),
        .dout1  (kern_dout1)
    );

    // Byte-select register, aligned with the 1-cycle SRAM read latency
    reg [1:0] kern_rd_off_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            kern_rd_off_q <= 2'd0;
        else if (kern_rd_en)
            kern_rd_off_q <= kern_rd_baddr[1:0];
    end

    assign kern_rd_data = (kern_rd_off_q == 2'd0) ? kern_dout1[7:0]   :
                          (kern_rd_off_q == 2'd1) ? kern_dout1[15:8]  :
                          (kern_rd_off_q == 2'd2) ? kern_dout1[23:16] :
                                                    kern_dout1[31:24];

endmodule
