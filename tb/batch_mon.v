// batch_mon.v - verification-only batch timing monitor (RTL simulation only; not part of the design)
//
// Compiled as an extra top module next to tb_conv_accel (like tb/cov_mon.v):
//   iverilog -g2005 -s tb_conv_accel -s batch_mon tb/tb_conv_accel.v tb/batch_mon.v -f rtl/files.f ...
// Prints, when the last job of the test is done:
//   BATCH <first acceptance> <last done> <total cycles>       batch total of the handout's bonus
//   JOB <j> acc <c> in_end <+c> feed_end <+c> exit_end <+c> done <+c> next_acc <+c>
// Times of a job are cycles after its acceptance:
//   in_end   - its last input word is taken
//   b0_end   - stream B0 (row 0 of the array) has finished
//   feed_end - last read of the image/kernel SRAM by the job (pixel streams and shadow-weight
//              loads): from here the next job could load (level A of the bonus plan)
//   exit_end - its last sum leaves the array into the output stage
//   done     - its done pulse
//   next_acc - the next job is accepted (-1 for the last job)
// Uses only names that the base and the overlapped controller share.
`timescale 1ns/1ps
module batch_mon;
    `define C tb_conv_accel.dut.u_ctrl
    `define T tb_conv_accel
    localparam MAXJ = 64;
    integer cyc = 0, na = 0, nd = 0, j;
    integer t_acc [0:MAXJ-1], t_in [0:MAXJ-1], t_feed [0:MAXJ-1], t_exit [0:MAXJ-1],
            t_done [0:MAXJ-1], t_b0 [0:MAXJ-1];
    reg b0_seen = 1'b0, in_seen = 1'b0;
    reg printed = 1'b0;


    initial for (j = 0; j < MAXJ; j = j + 1) begin
        t_acc[j] = -1; t_in[j] = -1; t_feed[j] = -1; t_exit[j] = -1; t_done[j] = -1; t_b0[j] = -1;
    end

    always @(posedge `T.clk) if (`T.rst_n) begin
        cyc = cyc + 1;
        // the job of the input side / schedule is the last accepted one (na - 1)
        if (`T.start && `T.ready === 1'b1) begin
            if (na < MAXJ) t_acc[na] = cyc;
            na = na + 1;
            in_seen = 1'b0; b0_seen = 1'b0;
        end else if (na > 0 && na <= MAXJ) begin
            if (!in_seen && !`C.in_loading && `C.run) begin
                t_in[na-1] = cyc; in_seen = 1'b1;
            end
            if (!b0_seen && `C.run && `C.done_b0 && in_seen) begin
                t_b0[na-1] = cyc; b0_seen = 1'b1;
            end
            if (`C.run && ((`C.img_p0_en && !`C.img_p0_we) || `C.img_p1_en))
                t_feed[na-1] = cyc;     // the last such cycle of the job is kept
            if (`C.run && `C.os_in_valid && !`C.os_stall)
                t_exit[na-1] = cyc;     // last sum of the job into the output stage
        end
        if (`T.done === 1'b1) begin
            if (nd < MAXJ) t_done[nd] = cyc;
            nd = nd + 1;
            if (nd == `T.njobs && !printed) begin
                printed = 1'b1;
                $display("BATCH %0d %0d %0d", t_acc[0], cyc, cyc - t_acc[0]);
                for (j = 0; j < nd && j < MAXJ; j = j + 1)
                    $display("JOB %0d acc %0d in_end %0d b0_end %0d feed_end %0d exit_end %0d done %0d next_acc %0d",
                             j, t_acc[j],
                             (t_in[j]   < 0) ? -1 : t_in[j]   - t_acc[j],
                             (t_b0[j]   < 0) ? -1 : t_b0[j]   - t_acc[j],
                             (t_feed[j] < 0) ? -1 : t_feed[j] - t_acc[j],
                             (t_exit[j] < 0) ? -1 : t_exit[j] - t_acc[j],
                             t_done[j] - t_acc[j],
                             (j + 1 < na) ? t_acc[j+1] - t_acc[j] : -1);
            end
        end
    end
endmodule
