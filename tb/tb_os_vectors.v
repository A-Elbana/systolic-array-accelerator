// tb_os_vectors.v - output-rule test of output_stage.v against vectors from model/gold.py
//
//   python3 scripts/mkosvec.py vec.txt
//   iverilog -g2005 -o os.vvp tb/tb_os_vectors.v rtl/output_stage.v && vvp -n os.vvp +vec=vec.txt
// Every vector is a full sum (acc, M, s) with its expected pixel. Between them the bench mixes
// in tile partial sums (in_psum = 1, must leave stage 1 unchanged) and random stall cycles, and
// changes cfg_scale/cfg_shift per vector, as the controller does. Pixels and partial sums are
// taken on cycles without stall, in order, and compared.
`timescale 1ns/1ps
module tb_os_vectors;
    reg clk = 0, rst_n = 0, stall = 0, in_valid = 0, in_psum = 0;
    reg [23:0] acc_in = 0;
    reg [7:0]  M = 1;
    reg [4:0]  s = 0;
    wire psum_valid, out_valid;
    wire [23:0] psum_data;
    wire [7:0]  pixel_out;
    wire [8:0]  meta_s1, meta_out;
    output_stage #(.MW(9)) dut (.clk(clk), .rst_n(rst_n), .stall(stall), .in_valid(in_valid),
        .in_psum(in_psum), .acc_in(acc_in), .meta_in(9'd0), .cfg_scale(M), .cfg_shift(s),
        .psum_valid(psum_valid), .psum_data(psum_data), .meta_s1(meta_s1),
        .out_valid(out_valid), .pixel_out(pixel_out), .meta_out(meta_out));
    always #5 clk = ~clk;

    localparam Q = 16;
    reg [7:0]  exp_q [0:Q-1];  reg [31:0] eacc_q [0:Q-1];
    reg [23:0] ps_q  [0:Q-1];
    integer eh = 0, et = 0, ph = 0, pt = 0;
    integer fd, r, nvec = 0, nchk = 0, npsum = 0, nerr = 0, seed = 11;
    reg [31:0] a, m, sh, e;
    reg [256*8-1:0] fname;
    reg eof = 0;

    // checker: on every rising edge without stall
    always @(posedge clk) if (rst_n && !stall) begin
        if (out_valid) begin
            if (eh == et) begin nerr = nerr + 1; $display("ERR pixel with nothing expected"); end
            else begin
                if (pixel_out !== exp_q[eh % Q]) begin
                    nerr = nerr + 1;
                    if (nerr < 20) $display("ERR acc=%0d got %0d exp %0d", eacc_q[eh % Q], pixel_out, exp_q[eh % Q]);
                end
                eh = eh + 1; nchk = nchk + 1;
            end
        end
        if (psum_valid) begin
            if (ph == pt) begin nerr = nerr + 1; $display("ERR psum with nothing expected"); end
            else begin
                if (psum_data !== ps_q[ph % Q]) begin
                    nerr = nerr + 1;
                    if (nerr < 20) $display("ERR psum got %0d exp %0d", psum_data, ps_q[ph % Q]);
                end
                ph = ph + 1; npsum = npsum + 1;
            end
        end
    end

    initial begin
        if (!$value$plusargs("vec=%s", fname)) fname = "vec.txt";
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("cannot open vectors"); $finish; end
        #23 rst_n = 1;
        while (!eof) begin
            @(negedge clk);
            stall = (($random(seed) & 7) == 0);
            if (stall) begin
                // inputs may change during a stall: the stage must ignore them
                in_valid = $random(seed); in_psum = $random(seed); acc_in = $random(seed);
            end else if (($random(seed) & 7) == 1) begin
                in_valid = 1; in_psum = 1; acc_in = $random(seed);
                ps_q[pt % Q] = acc_in; pt = pt + 1;
            end else if (($random(seed) & 7) == 2) begin
                in_valid = 0; in_psum = 0; acc_in = $random(seed);
            end else begin
                r = $fscanf(fd, "%h %h %h %h\n", a, m, sh, e);
                if (r != 4) begin eof = 1; in_valid = 0; end
                else begin
                    in_valid = 1; in_psum = 0; acc_in = a[23:0]; M = m[7:0]; s = sh[4:0];
                    exp_q[et % Q] = e[7:0]; eacc_q[et % Q] = a; et = et + 1; nvec = nvec + 1;
                end
            end
        end
        @(negedge clk); stall = 0; in_valid = 0;
        repeat (6) @(negedge clk);
        $display("[OS] vectors %0d, pixels checked %0d, partial sums checked %0d, errors %0d -> %0s",
                 nvec, nchk, npsum, nerr + (eh != et) + (ph != pt),
                 (nerr == 0 && eh == et && ph == pt && nchk == nvec) ? "PASS" : "FAIL");
        $finish;
    end
endmodule
