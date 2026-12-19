// ovl_mon.v - verification-only monitor of the overlapped version (bonus; RTL simulation only)
//
// Compiled as an extra top module next to tb_conv_accel with rtl/files_overlapped.f:
//   iverilog -g2005 -s tb_conv_accel -s ovl_mon tb/tb_conv_accel.v tb/ovl_mon.v -f rtl/files_overlapped.f ...
// +force_room: see below.
// Counts how often the job-boundary cases of out_ring_overlapped occur, so a passing run
// also shows that it reached them. Printed as "OVL <name> <count>" after the last done.
`timescale 1ns/1ps
module ovl_mon;
    `define R tb_conv_accel.dut.u_ring
    `define C tb_conv_accel.dut.u_ctrl
    `define T tb_conv_accel
    integer c_acc_early = 0;    // jobs accepted while the previous one was still being sent
    integer c_behind = 0;       // cycles with the reader on an older job than the writer
    integer c_full_b = 0;       // ring-full stalls while the reader is behind
    integer c_room = 0;         // cycles with start waiting only because the ring had no room
    integer c_fin_clr = 0;      // a job done in the same cycle as the next one is accepted
    integer c_switch = 0;       // reader moved on to a waiting newer job
    integer c_wrap = 0;         // a job's words start in one lap of the ring and end in the next
    reg printed = 1'b0;

    // +force_room: the ring offers room only when the reader is idle or finishes its job in
    // this cycle, so a waiting start is accepted exactly in the cycle of the previous job's
    // last word (done_with_accept). Legal: ready only rises later. Checks that corner.
    // Icarus 12 evaluates a forced expression only once, so the expression is a wire here
    // and the force connects room to that wire.
    wire room_forced = !`R.r_act || `R.r_fin;
    initial if ($test$plusargs("force_room"))
        force `R.room = room_forced;

    always @(posedge `T.clk) if (`T.rst_n) begin
        if (`C.accept && `R.r_act && !`R.r_fin)              c_acc_early = c_acc_early + 1;
        if (`R.r_act && !`R.r_same)                          c_behind    = c_behind + 1;
        if (`R.full_stall && !`R.r_same)                     c_full_b    = c_full_b + 1;
        if (`T.start && `C.state == 2'd0 && `C.rst_done && !`R.room) c_room = c_room + 1;
        if (`R.r_fin && `C.accept)                           c_fin_clr   = c_fin_clr + 1;
        if (`R.r_fin && !`R.r_same)                          c_switch    = c_switch + 1;
        if (`R.last_wr && (`R.w_off[9:7] != (`R.w_off + `C.total_words - 10'd1) >> 7))
                                                             c_wrap      = c_wrap + 1;
        if (!printed && `T.njobs > 0 && `T.n_done >= `T.njobs) begin
            printed = 1'b1;
            $display("OVL acc_early %0d", c_acc_early);
            $display("OVL reader_behind_cycles %0d", c_behind);
            $display("OVL full_while_behind %0d", c_full_b);
            $display("OVL start_blocked_by_room %0d", c_room);
            $display("OVL done_with_accept %0d", c_fin_clr);
            $display("OVL reader_switch %0d", c_switch);
            $display("OVL job_wraps_ring %0d", c_wrap);
        end
    end
endmodule
