// pass_tracker.v - Position in the pass schedule of one job
//
// A job is a sequence of passes.  Pass = (pair p, kernel tile kt):
//   - pair p computes output rows 2p (problem B) and 2p+1 (problem A);
//   - kt = {kr, kc} selects the 8 x 8 kernel tile (kernels larger than 8 x 8 have
//     four tiles, in the order 0, 1, 2, 3; smaller kernels have tile 0 only);
//   - a pass has L slots, n = 0..L-1; slot n carries pixel column 8*kc + n.
// Every consumer of the schedule (each pixel stream, the array entry and the array
// exit) runs its own tracker, started a fixed number of slots after the first one.
// Flip-flops: 5 + 2 + 6 + 1 = 14.

module pass_tracker (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       clr,          // job accepted: back to the first slot
    input  wire       adv,          // consume one slot

    input  wire       two_tiles,    // K > 8
    input  wire [5:0] lm1_0,        // L - 1 of passes with kc = 0
    input  wire [5:0] lm1_1,        // L - 1 of passes with kc = 1
    input  wire [4:0] last_pair,    // number of pairs - 1

    output reg  [4:0] p,
    output reg  [1:0] kt,
    output reg  [5:0] n,
    output reg        done,         // every slot of the job consumed

    output wire [5:0] lm1,          // L - 1 of the current pass
    output wire [4:0] np,           // the pass after the current one
    output wire [1:0] nkt,
    output wire       ndone         // the current pass is the last one
);
    wire last_tile = !two_tiles || (kt == 2'd3);

    assign lm1   = (two_tiles && kt[0]) ? lm1_1 : lm1_0;
    assign np    = last_tile ? p + 5'd1 : p;
    assign nkt   = last_tile ? 2'd0 : kt + 2'd1;
    assign ndone = last_tile && (p == last_pair);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p    <= 5'd0;
            kt   <= 2'd0;
            n    <= 6'd0;
            done <= 1'b0;
        end else if (clr) begin
            p    <= 5'd0;
            kt   <= 2'd0;
            n    <= 6'd0;
            done <= 1'b0;
        end else if (adv && !done) begin
            if (n == lm1) begin
                n    <= 6'd0;
                p    <= np;
                kt   <= nkt;
                done <= ndone;
            end else begin
                n <= n + 6'd1;
            end
        end
    end
endmodule
