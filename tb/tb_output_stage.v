// tb_output_stage.v - unit test of the 2-stage rescaler (rtl/output_stage.v)
//
//   iverilog -g2005 -o os.vvp tb/tb_output_stage.v rtl/output_stage.v && vvp -n os.vvp
//
// Expected results are computed here with 64-bit integers, independently of the RTL:
//   full sum    (in_psum = 0): pixel = min(floor((acc * M + 2^(s-1)) / 2^s), 255), the
//               2^(s-1) term being 0 for s = 0 (so exact halves round up), leaving stage 2;
//   partial sum (in_psum = 1): psum_data = acc, leaving stage 1; no pixel.
// Metadata travels with each value; a stall holds both stages. Directed cases cover
// s = 0 and s = 31, exact halves, values just below and above a half, saturation, the
// largest sum (256 x 255 x 255) with M = 255, and every M with s = 8; then random values
// with random stalls. Prints OUTPUT_STAGE_TESTS_PASSED or OUTPUT_STAGE_TESTS_FAILED.
`timescale 1ns/1ps
module tb_output_stage;
    reg         clk = 0, rst_n = 0, stall = 0, in_valid = 0, in_psum = 0;
    reg  [23:0] acc_in = 0;
    reg  [8:0]  meta_in = 0;
    reg  [7:0]  M = 1;
    reg  [4:0]  s = 0;
    wire        psum_valid, out_valid;
    wire [23:0] psum_data;
    wire [7:0]  pixel_out;
    wire [8:0]  meta_s1, meta_out;

    output_stage #(.MW(9)) dut (.clk(clk), .rst_n(rst_n), .stall(stall), .in_valid(in_valid),
        .in_psum(in_psum), .acc_in(acc_in), .meta_in(meta_in), .cfg_scale(M), .cfg_shift(s),
        .psum_valid(psum_valid), .psum_data(psum_data), .meta_s1(meta_s1),
        .out_valid(out_valid), .pixel_out(pixel_out), .meta_out(meta_out));

    always #5 clk = ~clk;

    function [7:0] rescale(input [23:0] a, input [7:0] m, input [4:0] sh);
        reg [63:0] p;
        begin
            p = a * m;
            if (sh != 0) p = p + (64'd1 << (sh - 1));
            p = p >> sh;
            rescale = (p > 255) ? 8'd255 : p[7:0];
        end
    endfunction

    // Model of the two stages
    reg        v1 = 0, ps1 = 0, v2 = 0;
    reg [23:0] a1 = 0;
    reg [7:0]  px2 = 0;
    reg [8:0]  m1 = 0, m2 = 0;
    reg [7:0]  M1q = 1;
    reg [4:0]  S1q = 0;
    reg        stall_q = 0;
    integer    errors = 0, npix = 0, npsum = 0, nstall = 0, seed = 5, i, j;

    always @(posedge clk) if (rst_n) begin
        if (!stall) begin
            v2  <= v1 && !ps1;
            px2 <= rescale(a1, M1q, S1q);
            m2  <= m1;
            v1  <= in_valid;
            ps1 <= in_valid && in_psum;
            a1  <= acc_in;
            m1  <= meta_in;
            M1q <= M;
            S1q <= s;
        end else
            nstall = nstall + 1;
    end

    always @(posedge clk) if (rst_n) begin
        #1;
        if (psum_valid !== (v1 && ps1) || out_valid !== v2) begin
            errors = errors + 1;
            if (errors <= 10) $display("ERROR t=%0t: valids psum %b/%b pixel %b/%b", $time,
                                       psum_valid, v1 && ps1, out_valid, v2);
        end
        if (v1 && ps1) begin
            npsum = npsum + 1;
            if (psum_data !== a1 || meta_s1 !== m1) begin
                errors = errors + 1;
                if (errors <= 10) $display("ERROR t=%0t: partial sum %0d, expected %0d", $time, psum_data, a1);
            end
        end
        if (v2 && !stall_q) begin
            npix = npix + 1;
            if (pixel_out !== px2 || meta_out !== m2) begin
                errors = errors + 1;
                if (errors <= 10) $display("ERROR t=%0t: pixel %0d meta %0d, expected %0d meta %0d",
                                           $time, pixel_out, meta_out, px2, m2);
            end
        end
    end
    always @(posedge clk) stall_q <= stall;

    // One value on the falling edge; random stall and idle cycles in between
    task put(input [23:0] a, input [7:0] m, input [4:0] sh, input psum, input integer stall_pct);
        begin
            @(negedge clk);
            while (($random(seed) & 32'h7FFF_FFFF) % 100 < stall_pct) begin
                stall = 1; in_valid = $random(seed); acc_in = $random(seed);
                @(negedge clk);
            end
            stall = 0; in_valid = 1; in_psum = psum; acc_in = a; M = m; s = sh;
            meta_in = $random(seed);
            @(negedge clk);
            in_valid = 0; in_psum = $random(seed); acc_in = $random(seed);
        end
    endtask

    initial begin
        #32 rst_n = 1;
        // s = 0: no rounding, saturates above 255
        put(24'd0, 8'd1, 5'd0, 0, 0);    put(24'd255, 8'd1, 5'd0, 0, 0);
        put(24'd256, 8'd1, 5'd0, 0, 0);  put(24'd17, 8'd15, 5'd0, 0, 0);
        // exact halves round up; just below a half rounds down
        put(24'd1, 8'd1, 5'd1, 0, 0);    put(24'd3, 8'd1, 5'd1, 0, 0);
        put(24'd5, 8'd1, 5'd2, 0, 0);    put(24'd6, 8'd1, 5'd2, 0, 0);
        put(24'd383, 8'd1, 5'd8, 0, 0);  put(24'd384, 8'd1, 5'd8, 0, 0);
        put(24'd65407, 8'd1, 5'd8, 0, 0); put(24'd65408, 8'd1, 5'd8, 0, 0);
        // largest sum, M = 255; s = 31
        put(24'd16646400, 8'd255, 5'd0, 0, 0);  put(24'd16646400, 8'd255, 5'd24, 0, 0);
        put(24'd16646400, 8'd255, 5'd31, 0, 0); put(24'hFFFFFF, 8'd255, 5'd31, 0, 0);
        put(24'd1, 8'd1, 5'd31, 0, 0);
        // partial sums pass unchanged, mixed with full sums
        put(24'hFFFFFF, 8'd200, 5'd3, 1, 0); put(24'd123456, 8'd7, 5'd9, 1, 0);
        put(24'd0, 8'd255, 5'd0, 1, 0);
        // every M, s = 8
        for (i = 1; i < 256; i = i + 1) put(24'd65536 + i, i[7:0], 5'd8, 0, 0);
        // every s, near-half values
        for (j = 1; j < 32; j = j + 1)
            for (i = -1; i <= 1; i = i + 1) put((24'd1 << (j > 24 ? 23 : j - 1)) + i, 8'd1, j[4:0], 0, 0);
        // random values with random stalls
        for (i = 0; i < 20000; i = i + 1)
            put($random(seed), $random(seed), $random(seed), ($random(seed) & 3) == 0, 30);
        repeat (4) @(negedge clk);
        if (errors == 0)
            $display("OUTPUT_STAGE_TESTS_PASSED (%0d pixels, %0d partial sums, %0d stall cycles)",
                     npix, npsum, nstall);
        else
            $display("OUTPUT_STAGE_TESTS_FAILED (%0d errors)", errors);
        $finish;
    end
endmodule
