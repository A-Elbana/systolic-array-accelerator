// mem_subsys.v - On-chip SRAM: 3 KB in two sky130 OpenRAM macros
//
//   u_sram_img (2 KB, 512 x 32, sky130_sram_2kbyte_1rw1r_32x512_8)
//     [  0..383]  image ring: 24 rows x 16 words, addr = {row slot[4:0], word[3:0]}
//     [384..447]  kernel: 16 rows x 4 words,     addr = {3'b110, row[3:0], word[1:0]}
//     port 0 (RW): kernel/image writes, two pixel streams, shadow-weight reads
//     port 1 (R) : the other pixel streams
//
//   u_sram_kp (1 KB, 256 x 32, sky130_sram_1kbyte_1rw1r_32x256_8)
//     [  0..127]  partial sums (K > 8): addr = {1'b0, m[5:0], problem}
//     [128..255]  output ring: packed output words, addr = {1'b1, word[6:0]}
//     port 0 (W) : partial-sum and output writes (byte masks)
//     port 1 (R) : partial-sum and output reads
//
// Total SRAM: 3,072 bytes (limit 8 KB).  Macro area 0.28 + 0.19 = 0.47 mm^2.
// Control pins of the macros are active low (csb, web).

module mem_subsys (
    input  wire        clk,

    // Image + kernel SRAM
    input  wire        img_p0_en,
    input  wire        img_p0_we,
    input  wire [8:0]  img_p0_addr,
    input  wire [31:0] img_p0_wdata,
    output wire [31:0] img_p0_rdata,
    input  wire        img_p1_en,
    input  wire [8:0]  img_p1_addr,
    output wire [31:0] img_p1_rdata,

    // Partial-sum + output SRAM
    input  wire        kp_p0_we,
    input  wire [3:0]  kp_p0_mask,
    input  wire [7:0]  kp_p0_addr,
    input  wire [31:0] kp_p0_wdata,
    input  wire        kp_p1_en,
    input  wire [7:0]  kp_p1_addr,
    output wire [31:0] kp_p1_rdata
);
    wire [31:0] kp_p0_rdata;    // port 0 of u_sram_kp only writes

    // The power pins (vccd1, vssd1) are connected by the flow (PDN_MACRO_CONNECTIONS).
    /* verilator lint_off PINMISSING */
    sky130_sram_2kbyte_1rw1r_32x512_8 u_sram_img (
        .clk0   (clk),
        .csb0   (!img_p0_en),
        .web0   (!img_p0_we),
        .wmask0 (4'hF),
        .addr0  (img_p0_addr),
        .din0   (img_p0_wdata),
        .dout0  (img_p0_rdata),
        .clk1   (clk),
        .csb1   (!img_p1_en),
        .addr1  (img_p1_addr),
        .dout1  (img_p1_rdata)
    );

    sky130_sram_1kbyte_1rw1r_32x256_8 u_sram_kp (
        .clk0   (clk),
        .csb0   (!kp_p0_we),
        .web0   (!kp_p0_we),
        .wmask0 (kp_p0_mask),
        .addr0  (kp_p0_addr),
        .din0   (kp_p0_wdata),
        .dout0  (kp_p0_rdata),
        .clk1   (clk),
        .csb1   (!kp_p1_en),
        .addr1  (kp_p1_addr),
        .dout1  (kp_p1_rdata)
    );
    /* verilator lint_on PINMISSING */

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ok = &{1'b0, kp_p0_rdata};
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
