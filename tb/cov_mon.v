// cov_mon.v - verification-only coverage monitor (RTL simulation only; not part of the design)
//
// Compiled as a second top module next to tb_conv_accel:
//   iverilog -g2005 -s tb_conv_accel -s cov_mon tb/tb_conv_accel.v tb/cov_mon.v -f rtl/files.f ...
// It counts how often the rare internal situations of the design occur, so a passing
// regression also shows that it reached the logic it was meant to test
// (docs/Verification and Testing.md, Step 0). Counts are printed as "COV <name> <count>"
// when the last job of the test is done.
`timescale 1ns/1ps
module cov_mon;
    `define C tb_conv_accel.dut.u_ctrl
    `define T tb_conv_accel
    reg clk_seen = 1'b0;
    integer c_starve = 0, c_tok = 0, c_psb = 0, c_psa = 0, c_ring = 0;
    integer c_img_full = 0, c_emit_blk = 0, c_sh_blk = 0, c_psa_blk = 0, c_ringrd_blk = 0;
    integer c_p1_multi = 0, c_acc_sh_act = 0, c_acc_sh_ready = 0, c_acc_infl = 0;
    integer c_in_gap_ready = 0, c_out_held = 0, c_two_tiles = 0, c_stall_cycles = 0;
    integer c_start_wait = 0;

    function integer popc6(input [5:0] v);
        popc6 = v[0] + v[1] + v[2] + v[3] + v[4] + v[5];
    endfunction

    always @(posedge `T.clk) if (`T.rst_n) begin
        if (`C.run && `C.stall)                      c_stall_cycles = c_stall_cycles + 1;
        if (`C.run && `C.stall_starve)               c_starve   = c_starve + 1;
        if (`C.run && `C.stall_tok)                  c_tok      = c_tok + 1;
        if (`C.run && `C.stall_psb)                  c_psb      = c_psb + 1;
        if (`C.run && `C.stall_psa)                  c_psa      = c_psa + 1;
        if (`C.run && `C.ring_full_stall)            c_ring     = c_ring + 1;
        if (`C.in_loading && !`C.in_kern && !`C.img_space) c_img_full = c_img_full + 1;
        if (`C.can_emit && !`C.p0_free)              c_emit_blk = c_emit_blk + 1;
        if (`C.sh_req && !`C.gnt_sh)                 c_sh_blk   = c_sh_blk + 1;
        if (`C.req_psa && !`C.gnt_psa)               c_psa_blk  = c_psa_blk + 1;
        if (`C.ring_rd_req && !`C.ring_rd_gnt)       c_ringrd_blk = c_ringrd_blk + 1;
        if (popc6(`C.req_a[6:1]) >= 2)               c_p1_multi = c_p1_multi + 1;
        if (`C.accept && `C.sh_act)                  c_acc_sh_act = c_acc_sh_act + 1;
        if (`C.accept && `C.sh_ready)                c_acc_sh_ready = c_acc_sh_ready + 1;
        if (`C.accept && (`C.sh_infl_lo || `C.sh_infl_hi)) c_acc_infl = c_acc_infl + 1;
        if (`T.in_ready === 1'b1 && !`T.in_valid)    c_in_gap_ready = c_in_gap_ready + 1;
        if (`T.out_valid === 1'b1 && !`T.out_ready)  c_out_held = c_out_held + 1;
        if (`C.accept && `C.two_tiles)               c_two_tiles = c_two_tiles + 1;
        if (`T.start && `T.ready !== 1'b1)           c_start_wait = c_start_wait + 1;
    end

    initial begin
        wait (`T.njobs > 0 && `T.n_done >= `T.njobs);
        repeat (20) @(posedge `T.clk);
        $display("COV stall_cycles %0d", c_stall_cycles);
        $display("COV stall_starve %0d", c_starve);
        $display("COV stall_tok %0d", c_tok);
        $display("COV stall_psb %0d", c_psb);
        $display("COV stall_psa %0d", c_psa);
        $display("COV ring_full_stall %0d", c_ring);
        $display("COV img_ring_full %0d", c_img_full);
        $display("COV emit_blocked_p0 %0d", c_emit_blk);
        $display("COV shadow_blocked_p0 %0d", c_sh_blk);
        $display("COV psa_lost_to_psb %0d", c_psa_blk);
        $display("COV ringrd_lost %0d", c_ringrd_blk);
        $display("COV p1_contention %0d", c_p1_multi);
        $display("COV accept_while_shadow_loading %0d", c_acc_sh_act);
        $display("COV accept_while_shadow_ready %0d", c_acc_sh_ready);
        $display("COV accept_while_shadow_read_inflight %0d", c_acc_infl);
        $display("COV in_ready_without_valid %0d", c_in_gap_ready);
        $display("COV out_word_held %0d", c_out_held);
        $display("COV jobs_two_tiles %0d", c_two_tiles);
        $display("COV start_waiting %0d", c_start_wait);
    end
endmodule
