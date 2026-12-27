// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Brings one signal into another clock domain through two registers

`default_nettype none

module synchronizer (
    input  var logic clk,
    input  var logic rst,

    // This comes from a register in another clock domain
    input  var logic async_in,
    output var logic sync_out
);

    (* ASYNC_REG = "TRUE" *) logic first_stage;
    (* ASYNC_REG = "TRUE" *) logic second_stage;

    always_ff @(posedge clk) begin
        if (rst) begin
            first_stage <= 1'b0;
            second_stage <= 1'b0;
        end else begin
            first_stage <= async_in;
            second_stage <= first_stage;
        end
    end

    assign sync_out = second_stage;

endmodule

`default_nettype wire
