// conv_accel.v - top module of the convolution accelerator (Course Project)
//
// Interface stub: the port list below is fixed and is checked automatically.
// Port names, directions and widths must not change. The body is written by the team.
//
// Port meanings: see the Specification in the project handout.
//
// Blocks: controller -> mem_subsys (image/kernel SRAMs + pixel feeder) -> systolic_array
// (one output row per pass) -> 4 x output_stage (4 output pixels per clock) -> group skid_buffer
// -> out_packer (1..4 pixels -> 32-bit words) -> skid_buffer (carries {last, word}) -> out_*.
// Design: docs/superpowers/specs/2026-12-14-controller-top-design.md.

module conv_accel (
  input         clk,              // clock, rising edge
  input         rst_n,            // asynchronous, active-low reset

  input  [6:0]  cfg_image_size,   // N
  input  [4:0]  cfg_kernel_size,  // K
  input  [7:0]  cfg_scale,        // M
  input  [4:0]  cfg_shift,        // s

  input         start,            // requests a job; held until accepted
  output        ready,            // a new job can be accepted
  output        done,             // one-cycle pulse after the last output word of a job

  input  [31:0] in_data,          // input word: 4 pixels, first pixel in bits 7:0
  input         in_valid,
  output        in_ready,

  output [31:0] out_data,         // output word: 4 pixels, first pixel in bits 7:0
  output        out_valid,
  input         out_ready
);

  // ------------------------------------------------------------------ controller
  wire        job_clear;
  wire [7:0]  m_q;
  wire [4:0]  s_q;
  wire        kern_wr_en, img_wr_en;
  wire [5:0]  kern_wr_waddr;
  wire [9:0]  img_wr_waddr;
  wire        feed_x_en, feed_y_en;
  wire [2:0]  feed_x_row, feed_y_row;
  wire [11:0] feed_x_baddr, feed_y_baddr;
  wire        kern_rd_en;
  wire [7:0]  kern_rd_baddr, kern_rd_data;
  wire        mac_valid, clear_acc, drain_en;

  // Weight register between the kernel SRAM and the array. The SRAM's .lib launches dout on
  // the falling clock edge, so without it the byte select, the broadcast to the top row and
  // the top-row MACs would all have to fit in half a clock period.
  reg  [7:0]  weight_q;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) weight_q <= 8'd0;
    else        weight_q <= kern_rd_data;
  end
  wire [3:0]  grp_valid;
  wire        grp_half, grp_last;
  wire        os_stall;
  wire        out_last;

  controller u_ctrl (
    .clk(clk), .rst_n(rst_n),
    .cfg_image_size(cfg_image_size), .cfg_kernel_size(cfg_kernel_size),
    .cfg_scale(cfg_scale), .cfg_shift(cfg_shift),
    .start(start), .ready(ready), .done(done),
    .in_valid(in_valid), .in_ready(in_ready),
    .out_last_xfer(out_valid && out_ready && out_last),
    .job_clear(job_clear), .m_q(m_q), .s_q(s_q),
    .kern_wr_en(kern_wr_en), .kern_wr_waddr(kern_wr_waddr),
    .img_wr_en(img_wr_en), .img_wr_waddr(img_wr_waddr),
    .feed_x_en(feed_x_en), .feed_x_row(feed_x_row), .feed_x_baddr(feed_x_baddr),
    .feed_y_en(feed_y_en), .feed_y_row(feed_y_row), .feed_y_baddr(feed_y_baddr),
    .kern_rd_en(kern_rd_en), .kern_rd_baddr(kern_rd_baddr),
    .mac_valid(mac_valid), .clear_acc(clear_acc), .drain_en(drain_en),
    .grp_valid(grp_valid), .grp_half(grp_half), .grp_last(grp_last),
    .os_stall(os_stall)
  );

  // ------------------------------------------------------------------ memory + feeder
  wire [63:0] row_pixels;

  mem_subsys u_mem (
    .clk(clk), .rst_n(rst_n), .job_clear(job_clear),
    .img_wr_en(img_wr_en), .img_wr_waddr(img_wr_waddr), .img_wr_data(in_data),
    .feed_x_en(feed_x_en), .feed_x_row(feed_x_row), .feed_x_baddr(feed_x_baddr),
    .feed_y_en(feed_y_en), .feed_y_row(feed_y_row), .feed_y_baddr(feed_y_baddr),
    .row_pixels(row_pixels),
    .kern_wr_en(kern_wr_en), .kern_wr_waddr(kern_wr_waddr), .kern_wr_data(in_data),
    .kern_rd_en(kern_rd_en), .kern_rd_baddr(kern_rd_baddr), .kern_rd_data(kern_rd_data)
  );

  // ------------------------------------------------------------------ systolic array
  wire [191:0] drain_out_flat;

  systolic_array u_array (
    .clk(clk), .rst_n(rst_n),
    .stall(1'b0), .clear_acc(clear_acc), .drain_en(drain_en),
    .pix_row_flat(row_pixels),
    .weight_in(weight_q), .mac_valid_in(mac_valid),
    .drain_out_flat(drain_out_flat)
  );

  // ------------------------------------------------------------------ 4 output lanes
  // Lane l takes array column 4*grp_half + l of the bottom row.
  wire [3:0]  lane_v;
  wire [31:0] lane_pix;

  genvar l;
  generate
    for (l = 0; l < 4; l = l + 1) begin : g_lane
      output_stage u_os (
        .clk(clk), .rst_n(rst_n), .stall(os_stall),
        .in_valid(grp_valid[l]),
        .acc_in(grp_half ? drain_out_flat[24*(4+l) +: 24] : drain_out_flat[24*l +: 24]),
        .cfg_scale(m_q), .cfg_shift(s_q),
        .out_valid(lane_v[l]), .pixel_out(lane_pix[8*l +: 8])
      );
    end
  endgenerate

  // The "last" flag travels with its group through the 2 output_stage pipeline stages.
  reg last_s1, last_s2;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      last_s1 <= 1'b0;
      last_s2 <= 1'b0;
    end else if (!os_stall) begin
      last_s1 <= grp_last;
      last_s2 <= last_s1;
    end
  end

  // ------------------------------------------------------------------ packer + output
  wire        pix_ready;
  wire        s_valid, s_ready, s_last;
  wire [31:0] s_data;
  wire [2:0]  pix_cnt = {2'b00, lane_v[0]} + {2'b00, lane_v[1]} +
                        {2'b00, lane_v[2]} + {2'b00, lane_v[3]};

  // Group skid: one pixel group {last, count, pixels} between the lanes and the packer. Its
  // s_ready is a register, so os_stall (and with it drain_en, which reaches every drain
  // register of the array) depends on registers only, not on the packer's logic. It holds at
  // most one group beside its output register and keeps the full rate of one group per clock.
  wire        g_s_ready, g_valid, g_last;
  wire [2:0]  g_cnt;
  wire [31:0] g_pix;

  skid_buffer #(.WIDTH(36)) u_gskid (
    .clk(clk), .rst_n(rst_n),
    .s_valid(lane_v[0]), .s_ready(g_s_ready), .s_data({last_s2 && lane_v[0], pix_cnt, lane_pix}),
    .m_valid(g_valid), .m_ready(pix_ready), .m_data({g_last, g_cnt, g_pix})
  );

  assign os_stall = lane_v[0] && !g_s_ready;

  out_packer u_pack (
    .clk(clk), .rst_n(rst_n), .job_clear(job_clear),
    .pix_valid(g_valid), .pix_ready(pix_ready),
    .pix_cnt(g_cnt), .pix_data(g_pix), .pix_last(g_last),
    .s_ready(s_ready), .s_valid(s_valid), .s_data(s_data), .s_last(s_last)
  );

  skid_buffer #(.WIDTH(33)) u_skid (
    .clk(clk), .rst_n(rst_n),
    .s_valid(s_valid), .s_ready(s_ready), .s_data({s_last, s_data}),
    .m_valid(out_valid), .m_ready(out_ready), .m_data({out_last, out_data})
  );

endmodule
