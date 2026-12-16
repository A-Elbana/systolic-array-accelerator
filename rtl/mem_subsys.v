// mem_subsys.v - 2 KB On-Chip SRAM Subsystem (2x 1KB Sky130 OpenRAM Macros)
//   - u_sram_img (1 KB, 32x256): 16-row circular row-aligned image buffer
//                                addr = {row[3:0], word_in_row[3:0]}
//   - u_sram_kp  (1 KB, 32x256): [0..63]   row-aligned kernel (16 rows x 4 words)
//                                [64..127] in-place 24-bit psum buffer for K > 8
// Total on-chip SRAM: 2,048 bytes (2 KB <= 8 KB budget, 0.38 mm^2 macro area).

module mem_subsys (
    input  wire        clk,

    // Image SRAM (u_sram_img)
    input  wire        img_wr_en,
    input  wire [7:0]  img_wr_addr,
    input  wire [31:0] img_wr_data,
    input  wire        img_rd0_en,
    input  wire [7:0]  img_rd0_addr,
    output wire [31:0] img_rd0_data,
    input  wire        img_rd1_en,
    input  wire [7:0]  img_rd1_addr,
    output wire [31:0] img_rd1_data,

    // Kernel + Psum SRAM (u_sram_kp)
    input  wire        kp_wr_en,
    input  wire [7:0]  kp_wr_addr,
    input  wire [31:0] kp_wr_data,
    input  wire        kp_rd0_en,
    input  wire [7:0]  kp_rd0_addr,
    output wire [31:0] kp_rd0_data,
    input  wire        kp_rd1_en,
    input  wire [7:0]  kp_rd1_addr,
    output wire [31:0] kp_rd1_data
);
    // u_sram_img Port 0 (RW) & Port 1 (R)
    wire       img_csb0  = !(img_wr_en || img_rd0_en);
    wire       img_web0  = !img_wr_en;
    wire [7:0] img_addr0 = img_wr_en ? img_wr_addr : img_rd0_addr;
    wire       img_csb1  = !img_rd1_en;

    // u_sram_kp Port 0 (RW) & Port 1 (R)
    wire       kp_csb0   = !(kp_wr_en || kp_rd0_en);
    wire       kp_web0   = !kp_wr_en;
    wire [7:0] kp_addr0  = kp_wr_en ? kp_wr_addr : kp_rd0_addr;
    wire       kp_csb1   = !kp_rd1_en;

    /* verilator lint_off PINMISSING */
    sky130_sram_1kbyte_1rw1r_32x256_8 u_sram_img (
        .clk0   (clk),
        .csb0   (img_csb0),
        .web0   (img_web0),
        .wmask0 (4'hF),
        .addr0  (img_addr0),
        .din0   (img_wr_data),
        .dout0  (img_rd0_data),
        .clk1   (clk),
        .csb1   (img_csb1),
        .addr1  (img_rd1_addr),
        .dout1  (img_rd1_data)
    );

    sky130_sram_1kbyte_1rw1r_32x256_8 u_sram_kp (
        .clk0   (clk),
        .csb0   (kp_csb0),
        .web0   (kp_web0),
        .wmask0 (4'hF),
        .addr0  (kp_addr0),
        .din0   (kp_wr_data),
        .dout0  (kp_rd0_data),
        .clk1   (clk),
        .csb1   (kp_csb1),
        .addr1  (kp_rd1_addr),
        .dout1  (kp_rd1_data)
    );
    /* verilator lint_on PINMISSING */
endmodule
