module tb_io_side;
    reg         clk = 0, rst_n = 0;
    reg         pix_valid = 0, pix_last = 0;
    reg  [7:0]  pix_data = 0;
    wire        pix_ready;
    wire        w_valid, w_ready;
    wire [31:0] w_data;
    wire        out_valid;
    wire [31:0] out_data;
    reg         out_ready = 0;

    reg        held = 0;
    reg [31:0] held_data = 0;
    reg [31:0] exp_words [0:4];
    integer    rx_idx = 0, errors = 0;

    out_packer u_pack (
        .clk(clk), .rst_n(rst_n),
        .pix_valid(pix_valid), .pix_ready(pix_ready),
        .pix_data(pix_data), .pix_last(pix_last),
        .word_valid(w_valid), .word_ready(w_ready), .word_data(w_data)
    );
    skid_buffer #(.WIDTH(32)) u_skid (
        .clk(clk), .rst_n(rst_n),
        .s_valid(w_valid), .s_ready(w_ready), .s_data(w_data),
        .m_valid(out_valid), .m_ready(out_ready), .m_data(out_data)
    );

    always #5 clk = ~clk;

    // Protocol monitor (same strict rule as official tb_conv_accel.v)
    always @(posedge clk) begin
        if (!rst_n) begin
            held <= 1'b0;
        end else begin
            if (held && (out_valid !== 1'b1 || out_data !== held_data)) begin
                $display("FAIL [protocol]: out_valid/out_data changed while stalled!");
                errors = errors + 1;
            end
            if (out_valid && out_ready) begin
                if (out_data !== exp_words[rx_idx]) begin
                    $display("FAIL [word %0d]: got %h, exp %h", rx_idx, out_data, exp_words[rx_idx]);
                    errors = errors + 1;
                end
                rx_idx = rx_idx + 1;
            end
            held      <= (out_valid && !out_ready);
            held_data <= out_data;
        end
    end

    task send_pix;
        input [7:0] val;
        input       is_last;
        begin
            @(negedge clk);
            pix_valid = 1'b1; pix_data = val; pix_last = is_last;
            @(posedge clk);
            while (!pix_ready) @(posedge clk);
            @(negedge clk);
            pix_valid = 1'b0; pix_last = 1'b0;
        end
    endtask

    initial begin
        // Job 1 (5 px): 01..05 -> 04030201, 00000005
        // Job 2 (6 px, stalled): 11..16 -> 14131211, 00001615
        // Job 3 (4 px): A1..A4 -> A4A3A2A1
        exp_words[0] = 32'h04030201; exp_words[1] = 32'h00000005;
        exp_words[2] = 32'h14131211; exp_words[3] = 32'h00001615;
        exp_words[4] = 32'hA4A3A2A1;

        #3; @(negedge clk); rst_n = 1'b1; out_ready = 1'b1;
        // Job 1 (full speed)
        send_pix(8'h01, 0); send_pix(8'h02, 0); send_pix(8'h03, 0);
        send_pix(8'h04, 0); send_pix(8'h05, 1);

        // Job 2 (stall out_ready=0 mid-job and on last word)
        @(negedge clk); out_ready = 1'b0;
        send_pix(8'h11, 0); send_pix(8'h12, 0); send_pix(8'h13, 0); send_pix(8'h14, 0);
        @(negedge clk); out_ready = 1'b1; @(posedge clk);
        @(negedge clk); out_ready = 1'b0;
        send_pix(8'h15, 0); send_pix(8'h16, 1);
        repeat (3) @(posedge clk);
        @(negedge clk); out_ready = 1'b1;

        // Job 3 (exact 4-byte multiple, back-to-back without reset)
        send_pix(8'hA1, 0); send_pix(8'hA2, 0); send_pix(8'hA3, 0); send_pix(8'hA4, 1);
        repeat (4) @(posedge clk);

        if (errors == 0 && rx_idx == 5) $display("ALL_IO_SIDE_TESTS_PASS (5/5 words + protocol clean)");
        else                            $display("IO_SIDE_TESTS_FAILED (errors=%0d, rx=%0d)", errors, rx_idx);
        $finish;
    end
endmodule