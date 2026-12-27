// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Starts a reset at once and ends it in step with the clock

`default_nettype none

module reset_synchronizer (
    input  var logic clk,
    input  var logic async_rst,
    output var logic sync_rst
);

    (* ASYNC_REG = "TRUE" *) logic first_stage;
    (* ASYNC_REG = "TRUE" *) logic second_stage;

    always_ff @(posedge clk or posedge async_rst) begin
        if (async_rst) begin
            first_stage <= 1'b1;
            second_stage <= 1'b1;
        end else begin
            first_stage <= 1'b0;
            second_stage <= first_stage;
        end
    end

    assign sync_rst = second_stage;

endmodule

`default_nettype wire
