// conv_accel_overlapped.v - CMPG307 VLSI Course Project (Fall 2026): 2D convolution
// accelerator, overlapped-jobs version (bonus; rtl/files_overlapped.f).  Same as
// conv_accel.v, with controller_overlapped and out_ring_overlapped: the next job is
// accepted when the current one has written its last pixel into the output ring,
// while the ring still sends that job's words; done comes from the ring.
//
// Blocks:
//   controller     - job FSM, input aligner, schedule, array feeder, shadow-weight
//                    loader, partial-sum fetch, SRAM port arbitration
//   systolic_array - 8 x 8 weight-stationary array, 64 identical PEs; every value
//                    moves one PE per cycle; every MAC (including the tile partial
//                    sums of kernels larger than 8 x 8) is done in the array
//   output_stage   - out = min(round(acc * M / 2^s), 255); passes tile partial sums
//   out_ring       - reorders the interleaved output rows through an SRAM ring and
//                    drives the output stream
//   mem_subsys     - 3 KB SRAM: 2 KB image/kernel + 1 KB partial sums/output ring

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
    // Configuration of the running job
    wire [7:0]  lat_scale;
    wire [4:0]  lat_shift;
    wire [5:0]  lat_o, job_o;
    wire [11:0] total_pix;
    wire [9:0]  total_words;
    wire        job_clr;

    // SRAM
    wire        img_p0_en, img_p0_we, img_p1_en;
    wire [8:0]  img_p0_addr, img_p1_addr;
    wire [31:0] img_p0_wdata, img_p0_rdata, img_p1_rdata;
    wire        kp_p0_we, kp_p1_en;
    wire [3:0]  kp_p0_mask;
    wire [7:0]  kp_p0_addr, kp_p1_addr;
    wire [31:0] kp_p0_wdata, kp_p1_rdata;

    // Systolic array
    wire        sa_stall, sa_sh_shift, sa_tok_in;
    wire [63:0] sa_sh_top, sa_feed;
    wire [23:0] sa_sum_in, sa_sum_out;

    // Output stage
    wire        os_stall, os_in_valid, os_in_psum, os_psum_valid, os_out_valid;
    wire [23:0] os_acc_in, os_psum_data;
    wire [8:0]  os_meta_in, os_meta_s1, os_meta_out;
    wire [7:0]  os_pixel;

    // Output ring
    wire        ring_take, ring_full_stall, ring_wr_en, ring_rd_req, ring_rd_gnt;
    wire        ring_last_wr, ring_room, ring_done;
    wire [3:0]  ring_wr_mask;
    wire [7:0]  ring_wr_addr, ring_rd_addr;
    wire [31:0] ring_wr_data;

    controller_overlapped u_ctrl (
        .clk             (clk),
        .rst_n           (rst_n),
        .cfg_image_size  (cfg_image_size),
        .cfg_kernel_size (cfg_kernel_size),
        .cfg_scale       (cfg_scale),
        .cfg_shift       (cfg_shift),
        .start           (start),
        .ready           (ready),
        .done            (done),
        .lat_scale       (lat_scale),
        .lat_shift       (lat_shift),
        .lat_o           (lat_o),
        .total_pix       (total_pix),
        .total_words     (total_words),
        .job_clr         (job_clr),
        .job_o           (job_o),
        .in_data         (in_data),
        .in_valid        (in_valid),
        .in_ready        (in_ready),
        .img_p0_en       (img_p0_en),
        .img_p0_we       (img_p0_we),
        .img_p0_addr     (img_p0_addr),
        .img_p0_wdata    (img_p0_wdata),
        .img_p0_rdata    (img_p0_rdata),
        .img_p1_en       (img_p1_en),
        .img_p1_addr     (img_p1_addr),
        .img_p1_rdata    (img_p1_rdata),
        .kp_p0_we        (kp_p0_we),
        .kp_p0_mask      (kp_p0_mask),
        .kp_p0_addr      (kp_p0_addr),
        .kp_p0_wdata     (kp_p0_wdata),
        .kp_p1_en        (kp_p1_en),
        .kp_p1_addr      (kp_p1_addr),
        .kp_p1_rdata     (kp_p1_rdata),
        .sa_stall        (sa_stall),
        .sa_sh_shift     (sa_sh_shift),
        .sa_sh_top       (sa_sh_top),
        .sa_tok_in       (sa_tok_in),
        .sa_sum_in       (sa_sum_in),
        .sa_feed         (sa_feed),
        .sa_sum_out      (sa_sum_out),
        .os_stall        (os_stall),
        .os_in_valid     (os_in_valid),
        .os_in_psum      (os_in_psum),
        .os_acc_in       (os_acc_in),
        .os_meta_in      (os_meta_in),
        .os_psum_valid   (os_psum_valid),
        .os_psum_data    (os_psum_data),
        .os_meta_s1      (os_meta_s1),
        .ring_take       (ring_take),
        .ring_full_stall (ring_full_stall),
        .ring_wr_en      (ring_wr_en),
        .ring_wr_mask    (ring_wr_mask),
        .ring_wr_addr    (ring_wr_addr),
        .ring_wr_data    (ring_wr_data),
        .ring_rd_req     (ring_rd_req),
        .ring_rd_addr    (ring_rd_addr),
        .ring_rd_gnt     (ring_rd_gnt),
        .ring_last_wr    (ring_last_wr),
        .ring_room       (ring_room),
        .ring_done       (ring_done)
    );

    mem_subsys u_mem (
        .clk          (clk),
        .img_p0_en    (img_p0_en),
        .img_p0_we    (img_p0_we),
        .img_p0_addr  (img_p0_addr),
        .img_p0_wdata (img_p0_wdata),
        .img_p0_rdata (img_p0_rdata),
        .img_p1_en    (img_p1_en),
        .img_p1_addr  (img_p1_addr),
        .img_p1_rdata (img_p1_rdata),
        .kp_p0_we     (kp_p0_we),
        .kp_p0_mask   (kp_p0_mask),
        .kp_p0_addr   (kp_p0_addr),
        .kp_p0_wdata  (kp_p0_wdata),
        .kp_p1_en     (kp_p1_en),
        .kp_p1_addr   (kp_p1_addr),
        .kp_p1_rdata  (kp_p1_rdata)
    );

    systolic_array u_sa (
        .clk      (clk),
        .rst_n    (rst_n),
        .stall    (sa_stall),
        .sh_shift (sa_sh_shift),
        .sh_top   (sa_sh_top),
        .tok_in   (sa_tok_in),
        .sum_in   (sa_sum_in),
        .feed     (sa_feed),
        .sum_out  (sa_sum_out)
    );

    output_stage #(.MW(9)) u_out_stage (
        .clk        (clk),
        .rst_n      (rst_n),
        .stall      (os_stall),
        .in_valid   (os_in_valid),
        .in_psum    (os_in_psum),
        .acc_in     (os_acc_in),
        .meta_in    (os_meta_in),
        .cfg_scale  (lat_scale),
        .cfg_shift  (lat_shift),
        .psum_valid (os_psum_valid),
        .psum_data  (os_psum_data),
        .meta_s1    (os_meta_s1),
        .out_valid  (os_out_valid),
        .pixel_out  (os_pixel),
        .meta_out   (os_meta_out)
    );

    out_ring_overlapped u_ring (
        .clk          (clk),
        .rst_n        (rst_n),
        .clr          (job_clr),
        .clr_o        (job_o),
        .cfg_o        (lat_o),
        .total_pix    (total_pix),
        .total_words  (total_words),
        .pix_valid    (os_out_valid),
        .pix_take     (ring_take),
        .pix          (os_pixel),
        .pix_q        (os_meta_out[8]),
        .pix_row_end  (os_meta_out[1]),
        .pix_job_last (os_meta_out[0]),
        .full_stall   (ring_full_stall),
        .wr_en        (ring_wr_en),
        .wr_mask      (ring_wr_mask),
        .wr_addr      (ring_wr_addr),
        .wr_data      (ring_wr_data),
        .rd_req       (ring_rd_req),
        .rd_addr      (ring_rd_addr),
        .rd_gnt       (ring_rd_gnt),
        .rd_data      (kp_p1_rdata),
        .out_data     (out_data),
        .out_valid    (out_valid),
        .out_ready    (out_ready),
        .last_wr      (ring_last_wr),
        .room         (ring_room),
        .done         (ring_done)
    );

    wire _unused_ok = &{1'b0, os_meta_out[7:2]};
endmodule
