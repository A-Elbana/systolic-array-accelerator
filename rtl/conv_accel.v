// conv_accel.v - CMPG307 VLSI Course Project (Fall 2026) - v3.0 WS-2D ULTRA
// Top-level 2D Convolution Accelerator:
//   - 8x8 2D Weight-Stationary Systolic Convolver (64 identical PEs, 0 ext adders)
//   - 2 KB On-Chip SRAM (2x 1KB Sky130 OpenRAM macros: circular image + kern/psum)
//   - 2-stage pipelined rescaler + 4-byte packer + 32-bit skid buffer

module conv_accel (
    input  wire        clk,
    input  wire        rst_n,

    input  wire [6:0]  cfg_image_size,
    input  wire [4:0]  cfg_kernel_size,
    input  wire [7:0]  cfg_scale,
    input  wire [4:0]  cfg_shift,
    input  wire        start,
    output wire        ready,
    output wire        done,

    input  wire [31:0] in_data,
    input  wire        in_valid,
    output wire        in_ready,

    output wire [31:0] out_data,
    output wire        out_valid,
    input  wire        out_ready
);
    wire [7:0]  lat_scale;
    wire [4:0]  lat_shift;

    // Image SRAM signals
    wire        img_wr_en, img_rd0_en, img_rd1_en;
    wire [7:0]  img_wr_addr, img_rd0_addr, img_rd1_addr;
    wire [31:0] img_wr_data, img_rd0_data, img_rd1_data;

    // Kernel + Psum SRAM signals
    wire        kp_wr_en, kp_rd0_en, kp_rd1_en;
    wire [7:0]  kp_wr_addr, kp_rd0_addr, kp_rd1_addr;
    wire [31:0] kp_wr_data, kp_rd0_data, kp_rd1_data;

    // Systolic array signals
    wire        sa_stall, sa_w_load_en;
    wire [63:0] sa_w_top_flat, sa_pix_left_flat;
    wire [21:0] sa_vsum_out;

    // Output pipeline signals
    wire        os_stall, os_in_valid, os_out_valid;
    wire [23:0] os_acc_in;
    wire [7:0]  os_pixel_out;
    wire        pack_pix_ready, pack_pix_last;
    wire        pack_word_valid, skid_s_ready;
    wire [31:0] pack_word_data;

    controller u_ctrl (
        .clk              (clk),
        .rst_n            (rst_n),
        .cfg_image_size   (cfg_image_size),
        .cfg_kernel_size  (cfg_kernel_size),
        .cfg_scale        (cfg_scale),
        .cfg_shift        (cfg_shift),
        .start            (start),
        .ready            (ready),
        .done             (done),
        .lat_scale        (lat_scale),
        .lat_shift        (lat_shift),
        .in_data          (in_data),
        .in_valid         (in_valid),
        .in_ready         (in_ready),
        .img_wr_en        (img_wr_en),
        .img_wr_addr      (img_wr_addr),
        .img_wr_data      (img_wr_data),
        .img_rd0_en       (img_rd0_en),
        .img_rd0_addr     (img_rd0_addr),
        .img_rd0_data     (img_rd0_data),
        .img_rd1_en       (img_rd1_en),
        .img_rd1_addr     (img_rd1_addr),
        .img_rd1_data     (img_rd1_data),
        .kp_wr_en         (kp_wr_en),
        .kp_wr_addr       (kp_wr_addr),
        .kp_wr_data       (kp_wr_data),
        .kp_rd0_en        (kp_rd0_en),
        .kp_rd0_addr      (kp_rd0_addr),
        .kp_rd0_data      (kp_rd0_data),
        .kp_rd1_en        (kp_rd1_en),
        .kp_rd1_addr      (kp_rd1_addr),
        .kp_rd1_data      (kp_rd1_data),
        .sa_stall         (sa_stall),
        .sa_w_load_en     (sa_w_load_en),
        .sa_w_top_flat    (sa_w_top_flat),
        .sa_pix_left_flat (sa_pix_left_flat),
        .sa_vsum_out      (sa_vsum_out),
        .os_stall         (os_stall),
        .os_in_valid      (os_in_valid),
        .os_acc_in        (os_acc_in),
        .os_out_valid     (os_out_valid),
        .pack_pix_ready   (pack_pix_ready),
        .pack_pix_last    (pack_pix_last),
        .out_valid_top    (out_valid)
    );

    mem_subsys u_mem (
        .clk          (clk),
        .img_wr_en    (img_wr_en),
        .img_wr_addr  (img_wr_addr),
        .img_wr_data  (img_wr_data),
        .img_rd0_en   (img_rd0_en),
        .img_rd0_addr (img_rd0_addr),
        .img_rd0_data (img_rd0_data),
        .img_rd1_en   (img_rd1_en),
        .img_rd1_addr (img_rd1_addr),
        .img_rd1_data (img_rd1_data),
        .kp_wr_en     (kp_wr_en),
        .kp_wr_addr   (kp_wr_addr),
        .kp_wr_data   (kp_wr_data),
        .kp_rd0_en    (kp_rd0_en),
        .kp_rd0_addr  (kp_rd0_addr),
        .kp_rd0_data  (kp_rd0_data),
        .kp_rd1_en    (kp_rd1_en),
        .kp_rd1_addr  (kp_rd1_addr),
        .kp_rd1_data  (kp_rd1_data)
    );

    systolic_array u_sa (
        .clk           (clk),
        .rst_n         (rst_n),
        .stall         (sa_stall),
        .w_load_en     (sa_w_load_en),
        .w_top_flat    (sa_w_top_flat),
        .pix_left_flat (sa_pix_left_flat),
        .vsum_out      (sa_vsum_out)
    );

    output_stage u_out_stage (
        .clk       (clk),
        .rst_n     (rst_n),
        .stall     (os_stall),
        .in_valid  (os_in_valid),
        .acc_in    (os_acc_in),
        .cfg_scale (lat_scale),
        .cfg_shift (lat_shift),
        .out_valid (os_out_valid),
        .pixel_out (os_pixel_out)
    );

    out_packer u_packer (
        .clk        (clk),
        .rst_n      (rst_n),
        .pix_valid  (os_out_valid),
        .pix_ready  (pack_pix_ready),
        .pix_data   (os_pixel_out),
        .pix_last   (pack_pix_last),
        .word_valid (pack_word_valid),
        .word_ready (skid_s_ready),
        .word_data  (pack_word_data)
    );

    skid_buffer #(.WIDTH(32)) u_skid (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (pack_word_valid),
        .s_ready (skid_s_ready),
        .s_data  (pack_word_data),
        .m_valid (out_valid),
        .m_ready (out_ready),
        .m_data  (out_data)
    );
endmodule
