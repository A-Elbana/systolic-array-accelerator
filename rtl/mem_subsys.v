// mem_subsys.v - 6 KB Sky130 OpenRAM Memory Subsystem + 8-Row Pixel Skew
// CMPG307 VLSI Course Project (Fall 2026) - Build Step 5
// Macros: 2x 2KB image (even/odd word), 1x 1KB kernel, 1x 1KB output strip

module mem_subsys (
    input  wire        clk,
    input  wire        rst_n,

    // --- Image SRAM Write Port (32-bit packed words, LSB-first) ---
    input  wire        img_wr_en,
    input  wire [9:0]  img_wr_addr,       // 0..1023 (4 KB = 1024 words)
    input  wire [31:0] img_wr_data,

    // --- Image SRAM Conflict-Free Dual Read Ports (1-cycle latency) ---
    input  wire        img_rd0_en,
    input  wire [11:0] img_rd0_byte_addr, // 0..4095
    output wire [31:0] img_rd0_word_out,
    output reg  [7:0]  img_rd0_byte_out,

    input  wire        img_rd1_en,
    input  wire [11:0] img_rd1_byte_addr, // 0..4095
    output wire [31:0] img_rd1_word_out,
    output reg  [7:0]  img_rd1_byte_out,

    // --- Kernel SRAM Write (32b) & Byte Read (1-cycle latency) ---
    input  wire        kern_wr_en,
    input  wire [5:0]  kern_wr_addr,      // 0..63 (256 B max)
    input  wire [31:0] kern_wr_data,
    input  wire        kern_rd_en,
    input  wire [7:0]  kern_rd_byte_addr, // 0..255
    output reg  [7:0]  kern_rd_byte_out,

    // --- Output Row-Strip Reorder SRAM (8 rows x 64 cols = 512 B) ---
    input  wire        out_wr_en,
    input  wire [2:0]  out_wr_row,        // 0..7 within 8-row strip
    input  wire [5:0]  out_wr_col,        // 0..63 global output col
    input  wire [7:0]  out_wr_byte,
    input  wire        out_rd_en,
    input  wire [2:0]  out_rd_row,        // 0..7
    input  wire [5:0]  out_rd_col,        // 0..63
    output reg  [7:0]  out_rd_byte_out,

    // --- 8-Row Triangular Pixel Skew Network (28 bytes = 224 FFs) ---
    input  wire        skew_en,
    input  wire        skew_clear,
    input  wire [63:0] pix_skew_in_flat,
    output wire [63:0] pix_skew_out_flat
);

    // =========================================================================
    // 1. Image SRAMs (2 x 2 KB, word-interleaved by word_addr[0])
    //    Port 0 = Write (when img_wr_en) OR Read A (when !img_wr_en)
    //    Port 1 = Read B (when !img_wr_en)
    // =========================================================================
    wire [9:0] rd0_word  = img_rd0_byte_addr[11:2];
    wire       rd0_bank  = rd0_word[0];
    wire [8:0] rd0_baddr = rd0_word[9:1];

    wire [9:0] rd1_word  = img_rd1_byte_addr[11:2];
    wire       rd1_bank  = rd1_word[0];
    wire [8:0] rd1_baddr = rd1_word[9:1];

    // Bank 0 (Even words) controls
    wire       b0_wr     = img_wr_en && !img_wr_addr[0];
    wire       b0_rd0    = !img_wr_en && img_rd0_en && !rd0_bank;
    wire       b0_csb0   = !(b0_wr || b0_rd0);
    wire       b0_web0   = !b0_wr;
    wire [8:0] b0_addr0  = b0_wr ? img_wr_addr[9:1] : rd0_baddr;
    wire       b0_csb1   = !(!img_wr_en && img_rd1_en && !rd1_bank);
    wire [31:0] b0_dout0, b0_dout1;

    // Bank 1 (Odd words) controls
    wire       b1_wr     = img_wr_en && img_wr_addr[0];
    wire       b1_rd0    = !img_wr_en && img_rd0_en && rd0_bank;
    wire       b1_csb0   = !(b1_wr || b1_rd0);
    wire       b1_web0   = !b1_wr;
    wire [8:0] b1_addr0  = b1_wr ? img_wr_addr[9:1] : rd0_baddr;
    wire       b1_csb1   = !(!img_wr_en && img_rd1_en && rd1_bank);
    wire [31:0] b1_dout0, b1_dout1;

    /* verilator lint_off PINMISSING */
    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram0 (
        .clk0   (clk),
        .csb0   (b0_csb0),
        .web0   (b0_web0),
        .wmask0 (4'b1111),
        .addr0  (b0_addr0),
        .din0   (img_wr_data),
        .dout0  (b0_dout0),
        .clk1   (clk),
        .csb1   (b0_csb1),
        .addr1  (rd1_baddr),
        .dout1  (b0_dout1)
    );

    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram1 (
        .clk0   (clk),
        .csb0   (b1_csb0),
        .web0   (b1_web0),
        .wmask0 (4'b1111),
        .addr0  (b1_addr0),
        .din0   (img_wr_data),
        .dout0  (b1_dout0),
        .clk1   (clk),
        .csb1   (b1_csb1),
        .addr1  (rd1_baddr),
        .dout1  (b1_dout1)
    );
    /* verilator lint_on PINMISSING */

    // 1-cycle alignment registers (6 FFs)
    reg       rd0_bank_q, rd1_bank_q;
    reg [1:0] rd0_off_q,  rd1_off_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd0_bank_q <= 1'b0;
            rd0_off_q  <= 2'd0;
            rd1_bank_q <= 1'b0;
            rd1_off_q  <= 2'd0;
        end else begin
            if (!img_wr_en && img_rd0_en) begin
                rd0_bank_q <= rd0_bank;
                rd0_off_q  <= img_rd0_byte_addr[1:0];
            end
            if (!img_wr_en && img_rd1_en) begin
                rd1_bank_q <= rd1_bank;
                rd1_off_q  <= img_rd1_byte_addr[1:0];
            end
        end
    end

    assign img_rd0_word_out = rd0_bank_q ? b1_dout0 : b0_dout0;
    assign img_rd1_word_out = rd1_bank_q ? b1_dout1 : b0_dout1;

    always @(*) begin
        case (rd0_off_q)
            2'd0: img_rd0_byte_out = img_rd0_word_out[7:0];
            2'd1: img_rd0_byte_out = img_rd0_word_out[15:8];
            2'd2: img_rd0_byte_out = img_rd0_word_out[23:16];
            2'd3: img_rd0_byte_out = img_rd0_word_out[31:24];
        endcase
        case (rd1_off_q)
            2'd0: img_rd1_byte_out = img_rd1_word_out[7:0];
            2'd1: img_rd1_byte_out = img_rd1_word_out[15:8];
            2'd2: img_rd1_byte_out = img_rd1_word_out[23:16];
            2'd3: img_rd1_byte_out = img_rd1_word_out[31:24];
        endcase
    end

    // =========================================================================
    // 2. Kernel SRAM (1 KB: 256 words x 32b; uses words 0..63)
    // =========================================================================
    wire [31:0] kern_dout0_unused;
    wire [31:0] kern_dout1;
    reg  [1:0]  kern_off_q;

    /* verilator lint_off PINMISSING */
    sky130_sram_1kbyte_1rw1r_32x256_8 u_kern_sram (
        .clk0   (clk),
        .csb0   (!kern_wr_en),
        .web0   (!kern_wr_en),
        .wmask0 (4'b1111),
        .addr0  ({2'b00, kern_wr_addr}),
        .din0   (kern_wr_data),
        .dout0  (kern_dout0_unused),
        .clk1   (clk),
        .csb1   (!(kern_rd_en && !kern_wr_en)),
        .addr1  ({2'b00, kern_rd_byte_addr[7:2]}),
        .dout1  (kern_dout1)
    );
    /* verilator lint_on PINMISSING */

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            kern_off_q <= 2'd0;
        else if (kern_rd_en && !kern_wr_en)
            kern_off_q <= kern_rd_byte_addr[1:0];
    end

    always @(*) begin
        case (kern_off_q)
            2'd0: kern_rd_byte_out = kern_dout1[7:0];
            2'd1: kern_rd_byte_out = kern_dout1[15:8];
            2'd2: kern_rd_byte_out = kern_dout1[23:16];
            2'd3: kern_rd_byte_out = kern_dout1[31:24];
        endcase
    end

    // =========================================================================
    // 3. Output Row-Strip Reorder SRAM (1 KB: 8 rows x 64 cols = 512 B)
    // =========================================================================
    wire [31:0] out_dout0_unused;
    wire [31:0] out_dout1;
    wire [3:0]  out_wmask = (4'b0001 << out_wr_col[1:0]);
    reg  [1:0]  out_off_q;

    /* verilator lint_off PINMISSING */
    sky130_sram_1kbyte_1rw1r_32x256_8 u_out_sram (
        .clk0   (clk),
        .csb0   (!out_wr_en),
        .web0   (!out_wr_en),
        .wmask0 (out_wmask),
        .addr0  ({1'b0, out_wr_row, out_wr_col[5:2]}),
        .din0   ({4{out_wr_byte}}),
        .dout0  (out_dout0_unused),
        .clk1   (clk),
        .csb1   (!(out_rd_en && !out_wr_en)),
        .addr1  ({1'b0, out_rd_row, out_rd_col[5:2]}),
        .dout1  (out_dout1)
    );
    /* verilator lint_on PINMISSING */

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            out_off_q <= 2'd0;
        else if (out_rd_en && !out_wr_en)
            out_off_q <= out_rd_col[1:0];
    end

    always @(*) begin
        case (out_off_q)
            2'd0: out_rd_byte_out = out_dout1[7:0];
            2'd1: out_rd_byte_out = out_dout1[15:8];
            2'd2: out_rd_byte_out = out_dout1[23:16];
            2'd3: out_rd_byte_out = out_dout1[31:24];
        endcase
    end

    // =========================================================================
    // 4. 8-Row Triangular Pixel Skew Network (0+1+2+3+4+5+6+7 = 28 B = 224 FFs)
    // =========================================================================
    reg [7:0] sk_r1_0;
    reg [7:0] sk_r2_0, sk_r2_1;
    reg [7:0] sk_r3_0, sk_r3_1, sk_r3_2;
    reg [7:0] sk_r4_0, sk_r4_1, sk_r4_2, sk_r4_3;
    reg [7:0] sk_r5_0, sk_r5_1, sk_r5_2, sk_r5_3, sk_r5_4;
    reg [7:0] sk_r6_0, sk_r6_1, sk_r6_2, sk_r6_3, sk_r6_4, sk_r6_5;
    reg [7:0] sk_r7_0, sk_r7_1, sk_r7_2, sk_r7_3, sk_r7_4, sk_r7_5, sk_r7_6;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sk_r1_0 <= 8'd0;
            sk_r2_0 <= 8'd0; sk_r2_1 <= 8'd0;
            sk_r3_0 <= 8'd0; sk_r3_1 <= 8'd0; sk_r3_2 <= 8'd0;
            sk_r4_0 <= 8'd0; sk_r4_1 <= 8'd0; sk_r4_2 <= 8'd0; sk_r4_3 <= 8'd0;
            sk_r5_0 <= 8'd0; sk_r5_1 <= 8'd0; sk_r5_2 <= 8'd0; sk_r5_3 <= 8'd0; sk_r5_4 <= 8'd0;
            sk_r6_0 <= 8'd0; sk_r6_1 <= 8'd0; sk_r6_2 <= 8'd0; sk_r6_3 <= 8'd0; sk_r6_4 <= 8'd0; sk_r6_5 <= 8'd0;
            sk_r7_0 <= 8'd0; sk_r7_1 <= 8'd0; sk_r7_2 <= 8'd0; sk_r7_3 <= 8'd0; sk_r7_4 <= 8'd0; sk_r7_5 <= 8'd0; sk_r7_6 <= 8'd0;
        end else if (skew_clear) begin
            sk_r1_0 <= 8'd0;
            sk_r2_0 <= 8'd0; sk_r2_1 <= 8'd0;
            sk_r3_0 <= 8'd0; sk_r3_1 <= 8'd0; sk_r3_2 <= 8'd0;
            sk_r4_0 <= 8'd0; sk_r4_1 <= 8'd0; sk_r4_2 <= 8'd0; sk_r4_3 <= 8'd0;
            sk_r5_0 <= 8'd0; sk_r5_1 <= 8'd0; sk_r5_2 <= 8'd0; sk_r5_3 <= 8'd0; sk_r5_4 <= 8'd0;
            sk_r6_0 <= 8'd0; sk_r6_1 <= 8'd0; sk_r6_2 <= 8'd0; sk_r6_3 <= 8'd0; sk_r6_4 <= 8'd0; sk_r6_5 <= 8'd0;
            sk_r7_0 <= 8'd0; sk_r7_1 <= 8'd0; sk_r7_2 <= 8'd0; sk_r7_3 <= 8'd0; sk_r7_4 <= 8'd0; sk_r7_5 <= 8'd0; sk_r7_6 <= 8'd0;
        end else if (skew_en) begin
            sk_r1_0 <= pix_skew_in_flat[15:8];

            sk_r2_0 <= pix_skew_in_flat[23:16]; sk_r2_1 <= sk_r2_0;

            sk_r3_0 <= pix_skew_in_flat[31:24]; sk_r3_1 <= sk_r3_0; sk_r3_2 <= sk_r3_1;

            sk_r4_0 <= pix_skew_in_flat[39:32]; sk_r4_1 <= sk_r4_0; sk_r4_2 <= sk_r4_1; sk_r4_3 <= sk_r4_2;

            sk_r5_0 <= pix_skew_in_flat[47:40]; sk_r5_1 <= sk_r5_0; sk_r5_2 <= sk_r5_1; sk_r5_3 <= sk_r5_2; sk_r5_4 <= sk_r5_3;

            sk_r6_0 <= pix_skew_in_flat[55:48]; sk_r6_1 <= sk_r6_0; sk_r6_2 <= sk_r6_1; sk_r6_3 <= sk_r6_2; sk_r6_4 <= sk_r6_3; sk_r6_5 <= sk_r6_4;

            sk_r7_0 <= pix_skew_in_flat[63:56]; sk_r7_1 <= sk_r7_0; sk_r7_2 <= sk_r7_1; sk_r7_3 <= sk_r7_2; sk_r7_4 <= sk_r7_3; sk_r7_5 <= sk_r7_4; sk_r7_6 <= sk_r7_5;
        end
    end

    assign pix_skew_out_flat = {
        sk_r7_6,
        sk_r6_5,
        sk_r5_4,
        sk_r4_3,
        sk_r3_2,
        sk_r2_1,
        sk_r1_0,
        pix_skew_in_flat[7:0]
    };

endmodule