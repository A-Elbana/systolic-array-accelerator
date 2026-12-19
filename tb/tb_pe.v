// tb_pe.v - unit test of one processing element (rtl/pe.v)
//
//   iverilog -g2005 -o pe.vvp tb/tb_pe.v rtl/pe.v && vvp -n pe.vvp
//
// Random inputs every cycle (applied on the falling edge, outputs checked after the rising
// edge) against a reference model of the PE:
//   - shadow weight: loaded from wsh_in when sh_shift = 1, also during a stall;
//   - not stalled: pix_out <= pix_in, tok_out <= tok_in, sum_out <= sum_in + pix_in * w_act
//     (24 bits), and w_act <= shadow weight when tok_in = 1 (from the next cycle on);
//   - stalled: pixel, sum, token and active weight hold.
// Directed cases: all-maximum operands, a token on every cycle, a long stall, and a reset in
// the middle of the run. Prints PE_TESTS_PASSED or PE_TESTS_FAILED (n errors).
`timescale 1ns/1ps
module tb_pe;
    reg         clk = 0, rst_n = 0;
    reg         stall = 0, sh_shift = 0, tok_in = 0;
    reg  [7:0]  wsh_in = 0, pix_in = 0;
    reg  [23:0] sum_in = 0;
    wire [7:0]  wsh_out, pix_out;
    wire        tok_out;
    wire [23:0] sum_out;

    pe dut (.clk(clk), .rst_n(rst_n), .stall(stall), .sh_shift(sh_shift),
            .wsh_in(wsh_in), .wsh_out(wsh_out), .tok_in(tok_in), .tok_out(tok_out),
            .pix_in(pix_in), .pix_out(pix_out), .sum_in(sum_in), .sum_out(sum_out));

    always #5 clk = ~clk;

    // Reference model
    reg  [7:0]  m_wsh = 0, m_wact = 0, m_pix = 0;
    reg         m_tok = 0;
    reg  [23:0] m_sum = 0;
    integer     errors = 0, checks = 0, macs = 0, seed = 7, mode = 0, i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_wsh <= 0; m_wact <= 0; m_pix <= 0; m_tok <= 0; m_sum <= 0;
        end else begin
            if (sh_shift) m_wsh <= wsh_in;
            if (!stall) begin
                if (tok_in) m_wact <= m_wsh;
                m_tok <= tok_in;
                m_pix <= pix_in;
                m_sum <= sum_in + pix_in * m_wact;
                macs  = macs + 1;
            end
        end
    end

    // Compare once the edge has settled
    always @(posedge clk) begin
        #1;
        checks = checks + 1;
        if (wsh_out !== m_wsh || pix_out !== m_pix || tok_out !== m_tok || sum_out !== m_sum) begin
            errors = errors + 1;
            if (errors <= 10)
                $display("ERROR t=%0t: wsh %0d/%0d pix %0d/%0d tok %0d/%0d sum %0d/%0d (dut/model)",
                         $time, wsh_out, m_wsh, pix_out, m_pix, tok_out, m_tok, sum_out, m_sum);
        end
    end

    // Stimulus on the falling edge. mode 0: random; 1: maximum operands; 2: token every
    // cycle; 3: long stall with shadow shifts.
    always @(negedge clk) if (rst_n) begin
        case (mode)
            1: begin
                stall = 0; sh_shift = $random(seed); tok_in = $random(seed);
                wsh_in = 8'd255; pix_in = 8'd255; sum_in = 24'hFFFFFF - ($random(seed) & 24'h1FFFF);
            end
            2: begin
                stall = ($random(seed) & 3) == 0; sh_shift = 1; tok_in = 1;
                wsh_in = $random(seed); pix_in = $random(seed); sum_in = $random(seed);
            end
            3: begin
                stall = 1; sh_shift = $random(seed); tok_in = $random(seed);
                wsh_in = $random(seed); pix_in = $random(seed); sum_in = $random(seed);
            end
            default: begin
                stall = ($random(seed) & 7) == 0; sh_shift = ($random(seed) & 3) == 0;
                tok_in = ($random(seed) & 7) == 0;
                wsh_in = $random(seed); pix_in = $random(seed); sum_in = $random(seed);
            end
        endcase
    end

    initial begin
        #32 rst_n = 1;
        mode = 0; repeat (20000) @(negedge clk);
        mode = 1; repeat (500)   @(negedge clk);
        mode = 2; repeat (500)   @(negedge clk);
        mode = 3; repeat (200)   @(negedge clk);
        mode = 0; repeat (300)   @(negedge clk);
        #2 rst_n = 0;                       // reset in the middle of the run
        #10 rst_n = 1;
        mode = 0; repeat (5000)  @(negedge clk);
        @(posedge clk); #2;
        if (errors == 0)
            $display("PE_TESTS_PASSED (%0d cycles checked, %0d MACs)", checks, macs);
        else
            $display("PE_TESTS_FAILED (%0d errors in %0d cycles)", errors, checks);
        $finish;
    end
endmodule
