// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Copies many bits at once when another clock domain asks, and holds them still while it reads

`default_nettype none

module capture_on_request #(
    parameter int DATA_BITS = 32
) (
    input  var logic                 clk,
    input  var logic                 rst,

    // A request is a change of this signal. The answer is done when done_toggle equals it
    input  var logic                 request_toggle,
    output var logic                 done_toggle,

    input  var logic [DATA_BITS-1:0] data,
    output var logic [DATA_BITS-1:0] held_data
);

    // This gives the histogram time to read the bin that was asked for
    localparam logic [3:0] WAIT_CYCLES = 4'd8;

    logic       request;
    logic [3:0] wait_count;

    synchronizer request_synchronizer (.*, .async_in(request_toggle), .sync_out(request));

    always_ff @(posedge clk) begin
        if (rst) begin
            wait_count <= 4'd0;
            done_toggle <= 1'b0;
        end else if (request == done_toggle) begin
            wait_count <= 4'd0;
        end else if (wait_count != WAIT_CYCLES) begin
            wait_count <= wait_count + 4'd1;
        end else begin
            done_toggle <= request;
        end
    end

    always_ff @(posedge clk) begin
        if ((request != done_toggle) && (wait_count == WAIT_CYCLES)) begin
            held_data <= data;
        end
    end

endmodule

`default_nettype wire
