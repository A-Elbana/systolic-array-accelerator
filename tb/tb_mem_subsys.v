`timescale 1ns/1ps
module tb_mem_subsys;
    reg         clk, rst_n;
    reg         img_wr_en, img_rd0_en, img_rd1_en;
    reg  [9:0]  img_wr_addr;
    reg  [31:0] img_wr_data;
    reg  [11:0] img_rd0_byte_addr, img_rd1_byte_addr;
    wire [31:0] img_rd0_word_out, img_rd1_word_out;
    wire [7:0]  img_rd0_byte_out, img_rd1_byte_out;

    reg         kern_wr_en, kern_rd_en;
    reg  [5:0]  kern_wr_addr;
    reg  [31:0] kern_wr_data;
    reg  [7:0]  kern_rd_byte_addr;
    wire [7:0]  kern_rd_byte_out;

    reg         out_wr_en, out_rd_en;
    reg  [2:0]  out_wr_row, out_rd_row;
    reg  [5:0]  out_wr_col, out_rd_col;
    reg  [7:0]  out_wr_byte;
    wire [7:0]  out_rd_byte_out;

    reg         skew_en, skew_clear;
    reg  [63:0] pix_skew_in_flat;
    wire [63:0] pix_skew_out_flat;

    mem_subsys dut (
        .clk(clk), .rst_n(rst_n),
        .img_wr_en(img_wr_en), .img_wr_addr(img_wr_addr), .img_wr_data(img_wr_data),
        .img_rd0_en(img_rd0_en), .img_rd0_byte_addr(img_rd0_byte_addr),
        .img_rd0_word_out(img_rd0_word_out), .img_rd0_byte_out(img_rd0_byte_out),
        .img_rd1_en(img_rd1_en), .img_rd1_byte_addr(img_rd1_byte_addr),
        .img_rd1_word_out(img_rd1_word_out), .img_rd1_byte_out(img_rd1_byte_out),
        .kern_wr_en(kern_wr_en), .kern_wr_addr(kern_wr_addr), .kern_wr_data(kern_wr_data),
        .kern_rd_en(kern_rd_en), .kern_rd_byte_addr(kern_rd_byte_addr),
        .kern_rd_byte_out(kern_rd_byte_out),
        .out_wr_en(out_wr_en), .out_wr_row(out_wr_row), .out_wr_col(out_wr_col),
        .out_wr_byte(out_wr_byte), .out_rd_en(out_rd_en), .out_rd_row(out_rd_row),
        .out_rd_col(out_rd_col), .out_rd_byte_out(out_rd_byte_out),
        .skew_en(skew_en), .skew_clear(skew_clear),
        .pix_skew_in_flat(pix_skew_in_flat), .pix_skew_out_flat(pix_skew_out_flat)
    );

    initial clk = 1'b0;
    always #10 clk = ~clk; // 20ns period (matches OpenRAM 3ns negedge output delay)

    integer i, r, c, err;
    reg [7:0] b0, b1, b2, b3, exp0, exp1;

    initial begin
        err = 0; rst_n = 1'b0;
        img_wr_en = 0; img_wr_addr = 0; img_wr_data = 0;
        img_rd0_en = 0; img_rd0_byte_addr = 0; img_rd1_en = 0; img_rd1_byte_addr = 0;
        kern_wr_en = 0; kern_wr_addr = 0; kern_wr_data = 0;
        kern_rd_en = 0; kern_rd_byte_addr = 0;
        out_wr_en = 0; out_wr_row = 0; out_wr_col = 0; out_wr_byte = 0;
        out_rd_en = 0; out_rd_row = 0; out_rd_col = 0;
        skew_en = 0; skew_clear = 0; pix_skew_in_flat = 64'd0;
        repeat (3) @(posedge clk);
        #1; rst_n = 1'b1;
        @(posedge clk);

        // --- TEST 1: Odd N=17 Image Write (289 bytes = 73 words) & Dual Unaligned Read ---
        for (i = 0; i < 73; i = i + 1) begin
            #1;
            b0 = (4*i + 0) & 8'hFF; b1 = (4*i + 1) & 8'hFF;
            b2 = (4*i + 2) & 8'hFF; b3 = (4*i + 3) & 8'hFF;
            img_wr_en = 1'b1; img_wr_addr = i[9:0];
            img_wr_data = {b3, b2, b1, b0};
            @(posedge clk);
        end
        #1; img_wr_en = 1'b0;
        @(posedge clk); // Let last negedge write commit

        for (c = 0; c < 17; c = c + 1) begin
            #1;
            img_rd0_en = 1'b1; img_rd0_byte_addr = 17 + c;
            img_rd1_en = 1'b1; img_rd1_byte_addr = 272 + c;
            @(posedge clk);     // OpenRAM latches addr; mem_subsys latches bank/off
            @(negedge clk); #5; // OpenRAM drives dout at negedge + 3ns
            exp0 = (17 + c) & 8'hFF;
            exp1 = (272 + c) & 8'hFF;
            if (img_rd0_byte_out !== exp0 || img_rd1_byte_out !== exp1) begin
                $display("FAIL T1 c=%0d: rd0=%h(exp %h) rd1=%h(exp %h)",
                         c, img_rd0_byte_out, exp0, img_rd1_byte_out, exp1);
                err = err + 1;
            end
        end

        // --- TEST 2: Same-Bank Conflict-Free Dual Read (both hit Bank 0) ---
        #1;
        img_rd0_en = 1'b1; img_rd0_byte_addr = 12'd2;
        img_rd1_en = 1'b1; img_rd1_byte_addr = 12'd11;
        @(posedge clk);
        @(negedge clk); #5;
        if (img_rd0_byte_out !== 8'd2 || img_rd1_byte_out !== 8'd11) begin
            $display("FAIL T2 same-bank: rd0=%h rd1=%h", img_rd0_byte_out, img_rd1_byte_out);
            err = err + 1;
        end
        #1; img_rd0_en = 1'b0; img_rd1_en = 1'b0;
        @(posedge clk);

        // --- TEST 3: Kernel SRAM (K=16 max = 256 bytes = 64 words) ---
        for (i = 0; i < 64; i = i + 1) begin
            #1;
            b0 = 8'hFF - (4*i + 0); b1 = 8'hFF - (4*i + 1);
            b2 = 8'hFF - (4*i + 2); b3 = 8'hFF - (4*i + 3);
            kern_wr_en = 1'b1; kern_wr_addr = i[5:0];
            kern_wr_data = {b3, b2, b1, b0};
            @(posedge clk);
        end
        #1; kern_wr_en = 1'b0;
        @(posedge clk);

        for (i = 0; i < 256; i = i + 1) begin
            #1; kern_rd_en = 1'b1; kern_rd_byte_addr = i[7:0];
            @(posedge clk);
            @(negedge clk); #5;
            exp0 = 8'hFF - i[7:0];
            if (kern_rd_byte_out !== exp0) begin
                $display("FAIL T3 kern[%0d]=%h exp %h", i, kern_rd_byte_out, exp0);
                err = err + 1;
            end
        end
        #1; kern_rd_en = 1'b0;
        @(posedge clk);

        // --- TEST 4: Output Row-Strip Masked Byte Write (O=19) & Row-Major Read ---
        for (c = 0; c < 19; c = c + 1) begin
            for (r = 0; r < 8; r = r + 1) begin
                #1;
                out_wr_en = 1'b1; out_wr_row = r[2:0]; out_wr_col = c[5:0];
                out_wr_byte = (r * 19 + c) & 8'hFF;
                @(posedge clk);
            end
        end
        #1; out_wr_en = 1'b0;
        @(posedge clk);

        for (r = 0; r < 8; r = r + 1) begin
            for (c = 0; c < 19; c = c + 1) begin
                #1; out_rd_en = 1'b1; out_rd_row = r[2:0]; out_rd_col = c[5:0];
                @(posedge clk);
                @(negedge clk); #5;
                exp0 = (r * 19 + c) & 8'hFF;
                if (out_rd_byte_out !== exp0) begin
                    $display("FAIL T4 out(%0d,%0d)=%h exp %h", r, c, out_rd_byte_out, exp0);
                    err = err + 1;
                end
            end
        end
        #1; out_rd_en = 1'b0;
        @(posedge clk);

        // --- TEST 5: 8-Row Triangular Pixel Skew Delay (row r delayed by r cycles) ---
        #1;
        skew_en = 1'b1;
        pix_skew_in_flat = {8'hA7, 8'hA6, 8'hA5, 8'hA4, 8'hA3, 8'hA2, 8'hA1, 8'hA0};
        #1;
        if (pix_skew_out_flat[7:0] !== 8'hA0) begin
            $display("FAIL T5 row 0=%h exp A0", pix_skew_out_flat[7:0]); err = err + 1;
        end
        for (r = 1; r < 8; r = r + 1) begin
            @(posedge clk); #1;
            pix_skew_in_flat = 64'd0; #1;
            if (pix_skew_out_flat[8*r +: 8] !== (8'hA0 + r[7:0])) begin
                $display("FAIL T5 row %0d=%h exp %h", r, pix_skew_out_flat[8*r +: 8], 8'hA0 + r);
                err = err + 1;
            end
        end

        if (err == 0)
            $display("ALL_MEM_SUBSYS_TESTS_PASS (5/5 checks clean)");
        else
            $display("MEM_SUBSYS_TESTS_FAILED (%0d errors)", err);
        $finish;
    end
endmodule