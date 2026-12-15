// skid_buffer.v - A simple skid buffer for pipelined data flow
// This module implements a 1-deep skid buffer to handle back-pressure.

module skid_buffer #(parameter WIDTH = 32) (
    input wire clk,
    input wire rst_n,
    // Upstream (internal output packer)
    input wire s_valid, // upstream has valid data
    output wire s_ready, // downstream ready (back-pressure)
    input wire [WIDTH-1:0] s_data, // Data payload
    // Downstream (external conv_accel output port)
    output reg m_valid, // m_data is valid
    input wire m_ready, // downstream ready (back-pressure)
    output reg [WIDTH-1:0] m_data // Data payload
);
    reg skid_valid; // stage 1 buffer full
    reg [WIDTH-1:0] skid_data; // stage 1 buffer data
    assign s_ready = !skid_valid; // Accept whenever buffer slot is free
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_valid <= 1'b0;
            m_data <= {WIDTH{1'b0}};
            skid_valid <= 1'b0;
            skid_data <= {WIDTH{1'b0}};
        end else if (m_ready || !m_valid) begin 
            if (skid_valid) begin
                m_valid <= 1'b1;
                m_data <= skid_data;
                skid_valid <= 1'b0;
            end else begin
                m_valid <= s_valid;
                m_data <= s_data;
            end
        end else if (s_valid && s_ready) begin
            skid_valid <= 1'b1;
            skid_data <= s_data;
        end
    end
endmodule



// Why do we even use a skid buffer? Why not just connect the upstream and downstream ready signals?

// Connecting the m_ready connection all the way through the pipeline will result in a Slow Clock, because within one clock cycle, the ready signal has to propagate through all the pipeline stages to cause a freeze and propagation delay will have to include the external input delay.

// Why do we have a separate m_valid when we can just use m_ready?

// According to AXI protocol, a sender's valid must not depend on the receiver's ready. The sender must assert valid whenever it has data to send, and the receiver must assert ready whenever it can accept data. See reference: https://support.arm.com/documentation/ihi0051/latest.

// 2.2 Handshake signaling
/*
This section gives details of the handshake signaling and defines the relationship of the TVALID and TREADY signals.

The TVALID and TREADY handshake determines when information is passed across the interface. A two-way flow control mechanism enables both the Transmitter and Receiver to control the rate at which the data and control information is transmitted across the interface.

For a transfer to occur, both TVALID and TREADY must be asserted. Either TVALID or TREADY can be asserted first, or both can be asserted in the same ACLK cycle.

A Transmitter is not permitted to wait until TREADY is asserted before asserting TVALID. Once TVALID is asserted, it must remain asserted until the handshake occurs.

A Receiver is permitted to wait for TVALID to be asserted before asserting TREADY. It is permitted that a Receiver asserts and deasserts TREADY without TVALID being asserted.

The following sections give examples of the handshake sequence.
*/
