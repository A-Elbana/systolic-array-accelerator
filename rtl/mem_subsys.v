// mem_subsys.v - 6 KB Sky130 OpenRAM Memory Subsystem + 8-Row Pixel Skew Network
// Macros: u_img_sram0, u_img_sram1 (2x2 KB), u_kern_sram (1 KB), u_out_sram (1 KB).

module mem_subsys (
    input  wire        clk,
    input  wire        rst_n,           // Async active-low reset (power-up only)
    input  wire        job_clear,       // 1 = clear per-job state on (start && ready)

    // Image SRAM interface (4 KB across u_img_sram0 [even] & u_img_sram1 [odd])
    input  wire        img_wr_en,       // 1 = 32-bit word write on Port 0; 0 = dual read
    input  wire [9:0]  img_wr_waddr,    // Word address 0..1023 (bit[0] selects bank)
    input  wire [31:0] img_wr_data,

    input  wire        img_rd_a_en,     // Port A read enable (uses SRAM Port 0)
    input  wire [11:0] img_rd_a_baddr,  // Arbitrary byte address 0..4095
    output wire [7:0]  img_rd_a_data,   // Valid 1 cycle after img_rd_a_en

    input  wire        img_rd_b_en,     // Port B read enable (uses SRAM Port 1)
    input  wire [11:0] img_rd_b_baddr,  // Arbitrary byte address 0..4095
    output wire [7:0]  img_rd_b_data,   // Valid 1 cycle after img_rd_b_en

    // Kernel SRAM interface (1 KB u_kern_sram: 256x32)
    input  wire        kern_wr_en,      // 1 = 32-bit word write on Port 0
    input  wire [5:0]  kern_wr_waddr,   // Word address 0..63
    input  wire [31:0] kern_wr_data,

    input  wire        kern_rd_en,      // 1 = byte read on Port 1
    input  wire [7:0]  kern_rd_baddr,   // Arbitrary byte address 0..255
    output wire [7:0]  kern_rd_data,    // Valid 1 cycle after kern_rd_en

    // Output row-strip reorder SRAM interface (1 KB u_out_sram: 256x32)
    input  wire        out_wr_en,       // 1 = masked byte write on Port 0 (S_DRAIN)
    input  wire [2:0]  out_wr_row,      // Tile-local row 0..7
    input  wire [5:0]  out_wr_col,      // Global output col 0..63
    input  wire [7:0]  out_wr_pixel,

    input  wire        out_rd_en,       // 1 = byte read on Port 1 (S_STREAM_OUT)
    input  wire [2:0]  out_rd_row,      // Tile-local row 0..7
    input  wire [5:0]  out_rd_col,      // Global output col 0..63
    output wire [7:0]  out_rd_pixel,    // Valid 1 cycle after out_rd_en

    // 8-row triangular pixel skew network (28 bytes = 224 FFs)
    input  wire        skew_en,         // 1 = shift rows 1..7 by r cycles
    input  wire        skew_clr,        // 1 = flush skew registers between tiles
    input  wire [63:0] raw_row_pixels,  // Flattened {row7[7:0], ..., row0[7:0]}
    output wire [63:0] skewed_pixels    // Flattened {skew7[7:0], ..., skew0[7:0]}
);

    // Dual-banked Image SRAMs (2 x 2 KB = 4 KB)
    wire       img_wr_bank   = img_wr_waddr[0];
    wire [8:0] img_wr_maddr  = img_wr_waddr[9:1];

    wire       img_rd_a_bank = img_rd_a_baddr[2];
    wire [8:0] img_rd_a_addr = img_rd_a_baddr[11:3];

    wire       img_rd_b_bank = img_rd_b_baddr[2];
    wire [8:0] img_rd_b_addr = img_rd_b_baddr[11:3];

    // Bank 0 control (csb0, web0, csb1 active-LOW; wmask0 active-HIGH)
    wire        sram0_wr_sel  =  img_wr_en && !img_wr_bank;
    wire        sram0_rda_sel = !img_wr_en && img_rd_a_en && !img_rd_a_bank;
    wire        sram0_rdb_sel = !img_wr_en && img_rd_b_en && !img_rd_b_bank;

    wire        sram0_csb0    = !(sram0_wr_sel || sram0_rda_sel);
    wire        sram0_web0    = !sram0_wr_sel;
    wire [8:0]  sram0_addr0   = sram0_wr_sel ? img_wr_maddr : img_rd_a_addr;
    wire        sram0_csb1    = !sram0_rdb_sel;
    wire [8:0]  sram0_addr1   = img_rd_b_addr;
    wire [31:0] sram0_dout0;
    wire [31:0] sram0_dout1;

    // Bank 1 control (csb0, web0, csb1 active-LOW; wmask0 active-HIGH)
    wire        sram1_wr_sel  =  img_wr_en && img_wr_bank;
    wire        sram1_rda_sel = !img_wr_en && img_rd_a_en && img_rd_a_bank;
    wire        sram1_rdb_sel = !img_wr_en && img_rd_b_en && img_rd_b_bank;

    wire        sram1_csb0    = !(sram1_wr_sel || sram1_rda_sel);
    wire        sram1_web0    = !sram1_wr_sel;
    wire [8:0]  sram1_addr0   = sram1_wr_sel ? img_wr_maddr : img_rd_a_addr;
    wire        sram1_csb1    = !sram1_rdb_sel;
    wire [8:0]  sram1_addr1   = img_rd_b_addr;
    wire [31:0] sram1_dout0;
    wire [31:0] sram1_dout1;

    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram0 (
        .clk0   (clk),
        .csb0   (sram0_csb0),
        .web0   (sram0_web0),
        .wmask0 (4'b1111),
        .addr0  (sram0_addr0),
        .din0   (img_wr_data),
        .dout0  (sram0_dout0),
        .clk1   (clk),
        .csb1   (sram0_csb1),
        .addr1  (sram0_addr1),
        .dout1  (sram0_dout1)
    );

    sky130_sram_2kbyte_1rw1r_32x512_8 u_img_sram1 (
        .clk0   (clk),
        .csb0   (sram1_csb0),
        .web0   (sram1_web0),
        .wmask0 (4'b1111),
        .addr0  (sram1_addr0),
        .din0   (img_wr_data),
        .dout0  (sram1_dout0),
        .clk1   (clk),
        .csb1   (sram1_csb1),
        .addr1  (sram1_addr1),
        .dout1  (sram1_dout1)
    );

    // Kernel SRAM (1 KB: 256x32)
    wire        kern_csb0  = !kern_wr_en;
    wire        kern_web0  = !kern_wr_en;
    wire [7:0]  kern_addr0 = {2'b00, kern_wr_waddr};
    wire        kern_csb1  = !kern_rd_en;
    wire [7:0]  kern_addr1 = {2'b00, kern_rd_baddr[7:2]};
    wire [31:0] kern_dout1;

    sky130_sram_1kbyte_1rw1r_32x256_8 u_kern_sram (
        .clk0   (clk),
        .csb0   (kern_csb0),
        .web0   (kern_web0),
        .wmask0 (4'b1111),
        .addr0  (kern_addr0),
        .din0   (kern_wr_data),
        .dout0  (),
        .clk1   (clk),
        .csb1   (kern_csb1),
        .addr1  (kern_addr1),
        .dout1  (kern_dout1)
    );

    // Output Row-Strip Reorder SRAM (1 KB: 256x32, 8 rows x up to 64 cols)
    wire        out_csb0   = !out_wr_en;
    wire        out_web0   = !out_wr_en;
    wire [3:0]  out_wmask0 = 4'b0001 << out_wr_col[1:0];
    wire [7:0]  out_addr0  = {1'b0, out_wr_row, out_wr_col[5:2]};
    wire        out_csb1   = !out_rd_en;
    wire [7:0]  out_addr1  = {1'b0, out_rd_row, out_rd_col[5:2]};
    wire [31:0] out_dout1;

    sky130_sram_1kbyte_1rw1r_32x256_8 u_out_sram (
        .clk0   (clk),
        .csb0   (out_csb0),
        .web0   (out_web0),
        .wmask0 (out_wmask0),
        .addr0  (out_addr0),
        .din0   ({4{out_wr_pixel}}),
        .dout0  (),
        .clk1   (clk),
        .csb1   (out_csb1),
        .addr1  (out_addr1),
        .dout1  (out_dout1)
    );

    // 1-Cycle Read Alignment Registers (10 FFs)
    reg       img_rd_a_bank_q;
    reg [1:0] img_rd_a_off_q;
    reg       img_rd_b_bank_q;
    reg [1:0] img_rd_b_off_q;
    reg [1:0] kern_rd_off_q;
    reg [1:0] out_rd_off_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            img_rd_a_bank_q <= 1'b0;
            img_rd_a_off_q  <= 2'd0;
            img_rd_b_bank_q <= 1'b0;
            img_rd_b_off_q  <= 2'd0;
            kern_rd_off_q   <= 2'd0;
            out_rd_off_q    <= 2'd0;
        end else if (job_clear) begin
            img_rd_a_bank_q <= 1'b0;
            img_rd_a_off_q  <= 2'd0;
            img_rd_b_bank_q <= 1'b0;
            img_rd_b_off_q  <= 2'd0;
            kern_rd_off_q   <= 2'd0;
            out_rd_off_q    <= 2'd0;
        end else begin
            if (!img_wr_en && img_rd_a_en) begin
                img_rd_a_bank_q <= img_rd_a_bank;
                img_rd_a_off_q  <= img_rd_a_baddr[1:0];
            end
            if (!img_wr_en && img_rd_b_en) begin
                img_rd_b_bank_q <= img_rd_b_bank;
                img_rd_b_off_q  <= img_rd_b_baddr[1:0];
            end
            if (kern_rd_en) begin
                kern_rd_off_q   <= kern_rd_baddr[1:0];
            end
            if (out_rd_en) begin
                out_rd_off_q    <= out_rd_col[1:0];
            end
        end
    end

    // Little-endian byte lane extraction aligned with OpenRAM 1-cycle dout
    wire [31:0] img_rd_a_word = img_rd_a_bank_q ? sram1_dout0 : sram0_dout0;
    wire [31:0] img_rd_b_word = img_rd_b_bank_q ? sram1_dout1 : sram0_dout1;

    assign img_rd_a_data = (img_rd_a_off_q == 2'd0) ? img_rd_a_word[7:0]   :
                           (img_rd_a_off_q == 2'd1) ? img_rd_a_word[15:8]  :
                           (img_rd_a_off_q == 2'd2) ? img_rd_a_word[23:16] :
                                                      img_rd_a_word[31:24];

    assign img_rd_b_data = (img_rd_b_off_q == 2'd0) ? img_rd_b_word[7:0]   :
                           (img_rd_b_off_q == 2'd1) ? img_rd_b_word[15:8]  :
                           (img_rd_b_off_q == 2'd2) ? img_rd_b_word[23:16] :
                                                      img_rd_b_word[31:24];

    assign kern_rd_data  = (kern_rd_off_q == 2'd0)  ? kern_dout1[7:0]      :
                           (kern_rd_off_q == 2'd1)  ? kern_dout1[15:8]     :
                           (kern_rd_off_q == 2'd2)  ? kern_dout1[23:16]    :
                                                      kern_dout1[31:24];

    assign out_rd_pixel  = (out_rd_off_q == 2'd0)   ? out_dout1[7:0]       :
                           (out_rd_off_q == 2'd1)   ? out_dout1[15:8]      :
                           (out_rd_off_q == 2'd2)   ? out_dout1[23:16]     :
                                                      out_dout1[31:24];

    // 8-Row Triangular Pixel Skew Network (28 bytes = 224 FFs)
    assign skewed_pixels[7:0] = raw_row_pixels[7:0]; // Row 0: 0-cycle delay

    genvar r, c;
    generate
        for (r = 1; r < 8; r = r + 1) begin : gen_skew_row
            wire [8*(r+1)-1:0] chain;
            assign chain[7:0] = raw_row_pixels[r*8 +: 8];

            for (c = 0; c < r; c = c + 1) begin : gen_skew_stage
                reg [7:0] delay_q;

                always @(posedge clk or negedge rst_n) begin
                    if (!rst_n) begin
                        delay_q <= 8'd0;
                    end else if (job_clear || skew_clr) begin
                        delay_q <= 8'd0;
                    end else if (skew_en) begin
                        delay_q <= chain[c*8 +: 8];
                    end
                end

                assign chain[(c+1)*8 +: 8] = delay_q;
            end

            assign skewed_pixels[r*8 +: 8] = chain[r*8 +: 8];
        end
    endgenerate

endmodule