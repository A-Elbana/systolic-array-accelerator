`timescale 1ns/1ps
// tb_mem_subsys.v - Testbench for mem_subsys.v (Build Step 5), using the REAL PDK SRAM models.
//
//   (a) write the full 4 KB image (1,024 words) and 64 kernel words
//   (b) 20,000 cycles of random activity on every read path at once:
//         - feed lanes X and Y load random rows from random byte addresses (aligned AND
//           unaligned, same or different banks); the 8 row registers are compared EVERY cycle
//           with a reference model (load 2 edges after the request, else shift one pixel out)
//         - random kernel byte reads, checked on the next edge
//   (c) rewrite part of the image and kernel (as a second job would) and repeat (b)
//   (d) feed requests made while img_wr_en = 1 are ignored (port 0 is writing)
//   (e) job_clear empties the 8 row registers
//   (f) INFO, not a check of our RTL: the PDK model makes dout X one edge after a read, so a
//       read result must be captured on the very next edge (see docs/mem_subsys_explained.md)
// The rows are also checked never to show X.
//
// Compile order matters: this file (which sets `timescale 1ns/1ps) must come BEFORE the
// macro models, which have no `timescale of their own.
//   PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
//   M=$PDK/libs.ref/sky130_sram_macros/verilog
//   iverilog -g2005 -Wall -s tb_mem_subsys -o sim_mem tb/tb_mem_subsys.v rtl/mem_subsys.v \
//            $M/sky130_sram_2kbyte_1rw1r_32x512_8.v $M/sky130_sram_1kbyte_1rw1r_32x256_8.v
//   vvp -n sim_mem
module tb_mem_subsys;
    reg clk = 0, rst_n = 0, job_clear = 0;
    reg         img_wr_en = 0; reg [9:0] img_wr_waddr = 0; reg [31:0] img_wr_data = 0;
    reg         fxe = 0, fye = 0; reg [2:0] fxr = 0, fyr = 0; reg [11:0] fxa = 0, fya = 0;
    wire [63:0] rowpix;
    reg         kwe = 0; reg [5:0] kwa = 0; reg [31:0] kwd = 0;
    reg         kre = 0; reg [7:0] kra = 0; wire [7:0] kd;

    mem_subsys dut (
        .clk(clk), .rst_n(rst_n), .job_clear(job_clear),
        .img_wr_en(img_wr_en), .img_wr_waddr(img_wr_waddr), .img_wr_data(img_wr_data),
        .feed_x_en(fxe), .feed_x_row(fxr), .feed_x_baddr(fxa),
        .feed_y_en(fye), .feed_y_row(fyr), .feed_y_baddr(fya),
        .row_pixels(rowpix),
        .kern_wr_en(kwe), .kern_wr_waddr(kwa), .kern_wr_data(kwd),
        .kern_rd_en(kre), .kern_rd_baddr(kra), .kern_rd_data(kd)
    );

    // Silence the models' per-access "Reading/Writing" messages
    defparam dut.u_img_sram0.VERBOSE = 0;
    defparam dut.u_img_sram1.VERBOSE = 0;
    defparam dut.u_kern_sram.VERBOSE = 0;

    always #5 clk = ~clk;

    reg [7:0] img  [0:4095];
    reg [7:0] ker  [0:255];
    integer seed = 32'h3E_0005, i, r, c, n, errors = 0, checks = 0;

    task fail;
        input [8*40-1:0] what;
        input [31:0] got;
        input [31:0] exp;
        begin
            errors = errors + 1;
            if (errors < 12) $display("FAIL [%0s] t=%0t: got %h, exp %h", what, $time, got, exp);
        end
    endtask

    task write_image_word;
        input integer w;
        input [31:0] d;
        begin
            img_wr_en = 1; img_wr_waddr = w; img_wr_data = d;
            {img[4*w+3], img[4*w+2], img[4*w+1], img[4*w]} = d;
            @(negedge clk);
            img_wr_en = 0;
        end
    endtask

    task write_kernel_word;
        input integer w;
        input [31:0] d;
        begin
            kwe = 1; kwa = w; kwd = d;
            {ker[4*w+3], ker[4*w+2], ker[4*w+1], ker[4*w]} = d;
            @(negedge clk);
            kwe = 0;
        end
    endtask

    // ---------------- reference model of the 8 row registers ----------------
    reg [31:0] mrow [0:7];
    reg        px_v, py_v;                 // request registered at the previous edge
    reg [2:0]  px_r, py_r;
    reg [31:0] px_d, py_d;                 // the 4 pixels that request will load

    function [31:0] four_pixels;
        input [11:0] b;
        begin
            four_pixels = {img[b + 12'd3], img[b + 12'd2], img[b + 12'd1], img[b]};
        end
    endfunction

    task model_reset;
        begin
            for (r = 0; r < 8; r = r + 1) mrow[r] = 32'd0;
            px_v = 0; py_v = 0;
        end
    endtask

    // Called right after each rising edge, with the request that was sampled on that edge
    task model_edge;
        input        xv;
        input [2:0]  xr;
        input [11:0] xa;
        input        yv;
        input [2:0]  yr;
        input [11:0] ya;
        begin
            for (r = 0; r < 8; r = r + 1) begin
                if (px_v && px_r == r)      mrow[r] = px_d;
                else if (py_v && py_r == r) mrow[r] = py_d;
                else                        mrow[r] = {8'd0, mrow[r][31:8]};
            end
            px_v = xv; px_r = xr; px_d = four_pixels(xa);
            py_v = yv; py_r = yr; py_d = four_pixels(ya);
        end
    endtask

    task check_rows;
        begin
            for (r = 0; r < 8; r = r + 1) begin
                checks = checks + 1;
                if (rowpix[8*r +: 8] !== mrow[r][7:0]) fail("row pixel", rowpix[8*r +: 8], mrow[r][7:0]);
            end
        end
    endtask

    // (b)/(c): random activity on every read path
    reg [7:0] ek;
    reg       pk;
    task random_activity;
        input integer cycles;
        begin
            pk = 0;
            for (n = 0; n <= cycles; n = n + 1) begin
                if (n < cycles) begin
                    fxe = ($random(seed) & 3) != 0; fye = ($random(seed) & 3) != 0;
                    fxr = $random(seed);
                    fyr = fxr + 3'd1 + ({$random(seed)} % 7);     // never the same row as X
                    fxa = {$random(seed)} % 4093;                 // 4 pixels stay inside the image
                    fya = {$random(seed)} % 4093;
                    if (($random(seed) & 7) == 0) fya = fxa;      // same address on both lanes
                    if (($random(seed) & 7) == 0) fxa = fxa & 12'hFFC;   // force aligned
                    kre = $random(seed);
                    kra = $random(seed);
                end else begin
                    fxe = 0; fye = 0; kre = 0;
                end
                @(posedge clk);
                // Kernel byte reads: sample AT the edge. Their data is only valid up to
                // this edge (the byte select and the SRAM output both change right after it).
                if (pk) begin checks = checks + 1; if (kd !== ek)  fail("kernel port", kd, ek); end
                pk = kre;
                // Row registers: check just after the edge, against the model
                model_edge(fxe, fxr, fxa, fye, fyr, fya);
                #1;
                check_rows;
                checks = checks + 1;
                if (^rowpix === 1'bx) fail("X on row pixels", 0, 0);
                ek = ker[kra];
                @(negedge clk);
            end
            // let the last requests land, then the rows empty out
            repeat (6) begin
                @(posedge clk); model_edge(0, 0, 0, 0, 0, 0); #1; check_rows; @(negedge clk);
            end
        end
    endtask

    initial begin
        model_reset;
        #12 rst_n = 1;
        @(negedge clk);

        // ===== (a) fill all memories =====
        for (i = 0; i < 1024; i = i + 1) write_image_word(i, $random(seed));
        for (i = 0; i < 64; i = i + 1)   write_kernel_word(i, $random(seed));
        model_reset;          // rows are all zero by now (nothing was loaded)

        // ===== (b) random activity =====
        random_activity(20000);
        $display("(a)+(b) done: %0d checks", checks);

        // ===== (c) second job: rewrite part of the image and kernel, repeat =====
        for (i = 0; i < 300; i = i + 1) write_image_word({$random(seed)} % 1024, $random(seed));
        for (i = 0; i < 16; i = i + 1)  write_kernel_word(i, $random(seed));
        random_activity(5000);
        $display("(c) done: %0d checks", checks);

        // ===== (d) feed requests during an image write are ignored =====
        img_wr_en = 1; img_wr_waddr = 10'd7; img_wr_data = 32'hA1B2C3D4;
        {img[31], img[30], img[29], img[28]} = 32'hA1B2C3D4;
        fxe = 1; fxr = 3'd2; fxa = 12'd100; fye = 1; fyr = 3'd5; fya = 12'd201;
        @(posedge clk); model_edge(0, 0, 0, 0, 0, 0); #1; check_rows;
        @(negedge clk); img_wr_en = 0; fxe = 0; fye = 0;
        repeat (3) begin
            @(posedge clk); model_edge(0, 0, 0, 0, 0, 0); #1; check_rows; @(negedge clk);
        end
        // and the written word reads back through a feed lane (unaligned, crossing words 7/8)
        fxe = 1; fxr = 3'd6; fxa = 12'd30;
        @(posedge clk); model_edge(1, 3'd6, 12'd30, 0, 0, 0); #1; check_rows;
        @(negedge clk); fxe = 0;
        repeat (5) begin
            @(posedge clk); model_edge(0, 0, 0, 0, 0, 0); #1; check_rows; @(negedge clk);
        end
        $display("(d) done: %0d checks", checks);

        // ===== (e) job_clear empties the rows =====
        fxe = 1; fxr = 3'd0; fxa = 12'd1; fye = 1; fyr = 3'd7; fya = 12'd2;
        @(negedge clk); fxe = 0; fye = 0;
        @(negedge clk);                                         // rows 0 and 7 now loaded
        job_clear = 1; @(posedge clk); #1; job_clear = 0;
        checks = checks + 1;
        if (rowpix !== 64'd0) fail("job_clear", rowpix[31:0], 0);
        model_reset;
        @(negedge clk);

        // ===== (f) INFO: read data lifetime in the PDK model =====
        kre = 1; kra = 8'd5; @(negedge clk); kre = 0;
        @(posedge clk);
        $display("INFO (f): kernel data at the edge after the read  = %h (expected %h)", kd, ker[5]);
        @(posedge clk); #2;
        $display("INFO (f): kernel data one edge later, no new read = %h (PDK model drives X)", kd);

        if (errors == 0) $display("ALL_MEM_SUBSYS_TESTS_PASS (%0d checks clean)", checks);
        else             $display("MEM_SUBSYS_TESTS_FAILED (%0d errors in %0d checks)", errors, checks);
        $finish;
    end
endmodule
