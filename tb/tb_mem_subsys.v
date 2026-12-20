// tb_mem_subsys.v - unit test of the on-chip memory (rtl/mem_subsys.v and its two SRAM macros)
//
//   S=$PDK_ROOT/sky130A/libs.ref/sky130_sram_macros/verilog
//   iverilog -g2005 -o mem.vvp tb/tb_mem_subsys.v rtl/mem_subsys.v \
//       $S/sky130_sram_1kbyte_1rw1r_32x256_8.v $S/sky130_sram_2kbyte_1rw1r_32x512_8.v
//   vvp -n mem.vvp
//
// Uses the PDK simulation models of the macros (they print one line per access). The bench
// keeps a copy of both memories and checks, through every port the design uses:
//   - image/kernel SRAM (512 words): writes through port 0, reads through port 0 and port 1;
//   - partial-sum/output SRAM (256 words): writes with byte masks through port 0, reads
//     through port 1; every mask value is used.
// Also a read on port 1 in the same cycle as a write to a different address on port 0, as
// the design does. Inputs change on the falling edge; read data is checked on the next
// rising edge, as the design samples it. Prints MEM_SUBSYS_TESTS_PASSED or _FAILED.
`timescale 1ns/1ps
module tb_mem_subsys;
    reg         clk = 0;
    reg         img_p0_en = 0, img_p0_we = 0, img_p1_en = 0;
    reg  [8:0]  img_p0_addr = 0, img_p1_addr = 0;
    reg  [31:0] img_p0_wdata = 0;
    wire [31:0] img_p0_rdata, img_p1_rdata;
    reg         kp_p0_we = 0, kp_p1_en = 0;
    reg  [3:0]  kp_p0_mask = 0;
    reg  [7:0]  kp_p0_addr = 0, kp_p1_addr = 0;
    reg  [31:0] kp_p0_wdata = 0;
    wire [31:0] kp_p1_rdata;

    mem_subsys dut (.clk(clk),
        .img_p0_en(img_p0_en), .img_p0_we(img_p0_we), .img_p0_addr(img_p0_addr),
        .img_p0_wdata(img_p0_wdata), .img_p0_rdata(img_p0_rdata),
        .img_p1_en(img_p1_en), .img_p1_addr(img_p1_addr), .img_p1_rdata(img_p1_rdata),
        .kp_p0_we(kp_p0_we), .kp_p0_mask(kp_p0_mask), .kp_p0_addr(kp_p0_addr),
        .kp_p0_wdata(kp_p0_wdata), .kp_p1_en(kp_p1_en), .kp_p1_addr(kp_p1_addr),
        .kp_p1_rdata(kp_p1_rdata));

    always #5 clk = ~clk;

    reg  [31:0] img [0:511];
    reg  [31:0] kp  [0:255];
    integer     errors = 0, nrd = 0, nwr = 0, seed = 9, i, n;
    reg  [31:0] w;

    task check(input [31:0] got, input [31:0] exp, input [8*12-1:0] what, input integer a);
        begin
            nrd = nrd + 1;
            if (got !== exp) begin
                errors = errors + 1;
                if (errors <= 10) $display("ERROR %0s addr %0d: read %h, expected %h", what, a, got, exp);
            end
        end
    endtask

    // ---- image/kernel SRAM ----
    task img_write(input [8:0] a, input [31:0] d);
        begin
            @(negedge clk);
            img_p0_en = 1; img_p0_we = 1; img_p0_addr = a; img_p0_wdata = d;
            img[a] = d; nwr = nwr + 1;
            @(negedge clk);
            img_p0_en = 0; img_p0_we = 0;
        end
    endtask

    // Reads a0 on port 0 and a1 on port 1 in the same cycle
    task img_read2(input [8:0] a0, input [8:0] a1);
        begin
            @(negedge clk);
            img_p0_en = 1; img_p0_we = 0; img_p0_addr = a0;
            img_p1_en = 1; img_p1_addr = a1;
            @(negedge clk);
            img_p0_en = 0; img_p1_en = 0;
            @(posedge clk);
            check(img_p0_rdata, img[a0], "img port 0", a0);
            check(img_p1_rdata, img[a1], "img port 1", a1);
        end
    endtask

    // ---- partial-sum/output SRAM ----
    task kp_write(input [7:0] a, input [3:0] m, input [31:0] d);
        begin
            @(negedge clk);
            kp_p0_we = 1; kp_p0_mask = m; kp_p0_addr = a; kp_p0_wdata = d;
            if (m[0]) kp[a][7:0]   = d[7:0];
            if (m[1]) kp[a][15:8]  = d[15:8];
            if (m[2]) kp[a][23:16] = d[23:16];
            if (m[3]) kp[a][31:24] = d[31:24];
            nwr = nwr + 1;
            @(negedge clk);
            kp_p0_we = 0;
        end
    endtask

    task kp_read(input [7:0] a);
        begin
            @(negedge clk);
            kp_p1_en = 1; kp_p1_addr = a;
            @(negedge clk);
            kp_p1_en = 0;
            @(posedge clk);
            check(kp_p1_rdata, kp[a], "kp port 1", a);
        end
    endtask

    // Port 1 reads address ra while port 0 writes address wa (wa != ra)
    task kp_read_while_write(input [7:0] ra, input [7:0] wa, input [3:0] m, input [31:0] d);
        begin
            @(negedge clk);
            kp_p1_en = 1; kp_p1_addr = ra;
            kp_p0_we = 1; kp_p0_mask = m; kp_p0_addr = wa; kp_p0_wdata = d;
            w = kp[ra];
            if (m[0]) kp[wa][7:0]   = d[7:0];
            if (m[1]) kp[wa][15:8]  = d[15:8];
            if (m[2]) kp[wa][23:16] = d[23:16];
            if (m[3]) kp[wa][31:24] = d[31:24];
            nwr = nwr + 1;
            @(negedge clk);
            kp_p1_en = 0; kp_p0_we = 0;
            @(posedge clk);
            check(kp_p1_rdata, w, "kp port 1", ra);
        end
    endtask

    initial begin
        #12;
        // Fill both macros (full words)
        for (i = 0; i < 512; i = i + 1) img_write(i, $random(seed));
        for (i = 0; i < 256; i = i + 1) kp_write(i, 4'hF, $random(seed));
        // Read every image word through both ports (port 1 in reverse order)
        for (i = 0; i < 512; i = i + 1) img_read2(i, 511 - i);
        // Every byte mask on the output-ring half, then read back
        for (i = 128; i < 256; i = i + 1) kp_write(i, i[3:0], $random(seed));
        for (i = 0; i < 256; i = i + 1) kp_read(i);
        // Random traffic: writes, masked writes, reads during writes
        for (n = 0; n < 3000; n = n + 1) begin
            case ($random(seed) & 3)
                0: img_write($random(seed), $random(seed));
                1: img_read2($random(seed), $random(seed));
                2: kp_read_while_write(n[7:0], n[7:0] + 8'd1 + ($random(seed) & 8'h7F),
                                       $random(seed), $random(seed));
                default: kp_read($random(seed));
            endcase
        end
        if (errors == 0)
            $display("MEM_SUBSYS_TESTS_PASSED (%0d writes, %0d reads checked)", nwr, nrd);
        else
            $display("MEM_SUBSYS_TESTS_FAILED (%0d errors in %0d reads)", errors, nrd);
        $finish;
    end
endmodule
