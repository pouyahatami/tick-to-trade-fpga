// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Brings a bus into another clock domain after a toggle says that it changed

`default_nettype none

module bus_synchronizer #(
    parameter int DATA_BITS = 32
) (
    input  var logic                 clk,
    input  var logic                 rst,

    // The sender changes both in the same cycle, then holds the bus still for at least 4 cycles
    input  var logic                 change_toggle,
    input  var logic [DATA_BITS-1:0] async_data,
    output var logic [DATA_BITS-1:0] sync_data
);

    logic toggle;
    logic toggle_previous;

    synchronizer toggle_synchronizer (.*, .async_in(change_toggle), .sync_out(toggle));

    // The bus has been still for a whole cycle when its toggle comes out of the synchronizer
    always_ff @(posedge clk) begin
        if (rst) begin
            toggle_previous <= 1'b0;
            sync_data <= '0;
        end else begin
            toggle_previous <= toggle;
            if (toggle != toggle_previous) begin
                sync_data <= async_data;
            end
        end
    end

endmodule

`default_nettype wire
