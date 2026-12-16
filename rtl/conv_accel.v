// CMPG307 VLSI Course Project (Fall 2026) - Build Step 6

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
    // Internal interconnect wires
    wire [7:0]   lat_scale;
    wire [4:0]   lat_shift;

    wire         img_wr_en, img_rd0_en, img_rd1_en;
    wire [9:0]   img_wr_addr;
    wire [11:0]  img_rd0_byte_addr, img_rd1_byte_addr;
    wire [31:0]  img_rd0_word_unused, img_rd1_word_unused;
    wire [7:0]   img_rd0_byte_out, img_rd1_byte_out;

    wire         kern_wr_en, kern_rd_en;
    wire [5:0]   kern_wr_addr;
    wire [7:0]   kern_rd_byte_addr, kern_rd_byte_out;

    wire         out_wr_en, out_rd_en;
    wire [2:0]   out_wr_row, out_rd_row;
    wire [5:0]   out_wr_col, out_rd_col;
    wire [7:0]   out_wr_byte, out_rd_byte_out;

    wire         skew_en, skew_clear;
    wire [63:0]  pix_skew_in_flat, pix_skew_out_flat;

    wire         sa_stall, sa_clear_acc, sa_drain_en, sa_mac_valid_in;
    wire [7:0]   sa_weight_in;
    wire [191:0] sa_drain_out_flat;

    wire         os_in_valid, os_out_valid;
    wire [2:0]   os_drain_col_sel;
    wire [7:0]   os_pixel_out;
    reg  [23:0]  os_acc_mux;

    wire         pack_pix_valid, pack_pix_ready, pack_pix_last;
    wire [7:0]   pack_pix_data;
    wire         pack_word_valid, skid_s_ready;
    wire [31:0]  pack_word_data;

    // 8:1 drain column mux (24-bit accumulator -> output_stage)
    always @(*) begin
        case (os_drain_col_sel)
            3'd0: os_acc_mux = sa_drain_out_flat[23:0];
            3'd1: os_acc_mux = sa_drain_out_flat[47:24];
            3'd2: os_acc_mux = sa_drain_out_flat[71:48];
            3'd3: os_acc_mux = sa_drain_out_flat[95:72];
            3'd4: os_acc_mux = sa_drain_out_flat[119:96];
            3'd5: os_acc_mux = sa_drain_out_flat[143:120];
            3'd6: os_acc_mux = sa_drain_out_flat[167:144];
            3'd7: os_acc_mux = sa_drain_out_flat[191:168];
        endcase
    end

    reg        os_v_pipe;
    reg [23:0] os_acc_pipe;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            os_v_pipe   <= 1'b0;
            os_acc_pipe <= 24'd0;
        end else begin
            os_v_pipe   <= os_in_valid;
            os_acc_pipe <= os_in_valid ? os_acc_mux : 24'd0;
        end
    end

    controller u_ctrl (
        .clk(clk), .rst_n(rst_n),
        .cfg_image_size(cfg_image_size), .cfg_kernel_size(cfg_kernel_size),
        .cfg_scale(cfg_scale), .cfg_shift(cfg_shift),
        .start(start), .ready(ready), .done(done),
        .in_valid(in_valid), .in_ready(in_ready),
        .lat_scale(lat_scale), .lat_shift(lat_shift),
        .img_wr_en(img_wr_en), .img_wr_addr(img_wr_addr),
        .img_rd0_en(img_rd0_en), .img_rd0_byte_addr(img_rd0_byte_addr),
        .img_rd0_byte_out(img_rd0_byte_out),
        .img_rd1_en(img_rd1_en), .img_rd1_byte_addr(img_rd1_byte_addr),
        .img_rd1_byte_out(img_rd1_byte_out),
        .kern_wr_en(kern_wr_en), .kern_wr_addr(kern_wr_addr),
        .kern_rd_en(kern_rd_en), .kern_rd_byte_addr(kern_rd_byte_addr),
        .kern_rd_byte_out(kern_rd_byte_out),
        .out_wr_en(out_wr_en), .out_wr_row(out_wr_row), .out_wr_col(out_wr_col),
        .out_wr_byte(out_wr_byte), .out_rd_en(out_rd_en), .out_rd_row(out_rd_row),
        .out_rd_col(out_rd_col), .out_rd_byte_out(out_rd_byte_out),
        .skew_en(skew_en), .skew_clear(skew_clear),
        .pix_skew_in_flat(pix_skew_in_flat),
        .sa_stall(sa_stall), .sa_clear_acc(sa_clear_acc), .sa_drain_en(sa_drain_en),
        .sa_weight_in(sa_weight_in), .sa_mac_valid_in(sa_mac_valid_in),
        .os_in_valid(os_in_valid), .os_drain_col_sel(os_drain_col_sel),
        .os_out_valid(os_out_valid), .os_pixel_out(os_pixel_out),
        .pack_pix_valid(pack_pix_valid), .pack_pix_ready(pack_pix_ready),
        .pack_pix_data(pack_pix_data), .pack_pix_last(pack_pix_last),
        .skid_m_valid(out_valid), .skid_s_ready(skid_s_ready)
    );

    mem_subsys u_mem (
        .clk(clk), .rst_n(rst_n),
        .img_wr_en(img_wr_en), .img_wr_addr(img_wr_addr), .img_wr_data(in_data),
        .img_rd0_en(img_rd0_en), .img_rd0_byte_addr(img_rd0_byte_addr),
        .img_rd0_word_out(img_rd0_word_unused), .img_rd0_byte_out(img_rd0_byte_out),
        .img_rd1_en(img_rd1_en), .img_rd1_byte_addr(img_rd1_byte_addr),
        .img_rd1_word_out(img_rd1_word_unused), .img_rd1_byte_out(img_rd1_byte_out),
        .kern_wr_en(kern_wr_en), .kern_wr_addr(kern_wr_addr), .kern_wr_data(in_data),
        .kern_rd_en(kern_rd_en), .kern_rd_byte_addr(kern_rd_byte_addr),
        .kern_rd_byte_out(kern_rd_byte_out),
        .out_wr_en(out_wr_en), .out_wr_row(out_wr_row), .out_wr_col(out_wr_col),
        .out_wr_byte(out_wr_byte), .out_rd_en(out_rd_en), .out_rd_row(out_rd_row),
        .out_rd_col(out_rd_col), .out_rd_byte_out(out_rd_byte_out),
        .skew_en(skew_en), .skew_clear(skew_clear),
        .pix_skew_in_flat(pix_skew_in_flat), .pix_skew_out_flat(pix_skew_out_flat)
    );

    systolic_array u_sa (
        .clk(clk), .rst_n(rst_n),
        .stall(sa_stall), .clear_acc(sa_clear_acc), .drain_en(sa_drain_en),
        .pix_row_flat(pix_skew_out_flat),
        .weight_in(sa_weight_in), .mac_valid_in(sa_mac_valid_in),
        .drain_out_flat(sa_drain_out_flat)
    );

    output_stage u_out_stg (
        .clk(clk), .rst_n(rst_n), .stall(1'b0),
        .in_valid(os_v_pipe), .acc_in(os_acc_pipe),
        .cfg_scale(lat_scale), .cfg_shift(lat_shift),
        .out_valid(os_out_valid), .pixel_out(os_pixel_out)
    );

    out_packer u_packer (
        .clk(clk), .rst_n(rst_n),
        .pix_valid(pack_pix_valid), .pix_ready(pack_pix_ready),
        .pix_data(pack_pix_data), .pix_last(pack_pix_last),
        .word_valid(pack_word_valid), .word_ready(skid_s_ready),
        .word_data(pack_word_data)
    );

    skid_buffer #(.WIDTH(32)) u_skid (
        .clk(clk), .rst_n(rst_n),
        .s_valid(pack_word_valid), .s_ready(skid_s_ready), .s_data(pack_word_data),
        .m_valid(out_valid), .m_ready(out_ready), .m_data(out_data)
    );
endmodule