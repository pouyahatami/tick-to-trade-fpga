// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Block RAM with one write port and one read port that answers on the next cycle

`default_nettype none

module simple_dual_port_ram #(
    parameter int ADDRESS_BITS = 11,
    parameter int DATA_BITS = 32
) (
    input  var logic                    clk,

    input  var logic                    write_enable,
    input  var logic [ADDRESS_BITS-1:0] write_address,
    input  var logic [DATA_BITS-1:0]    write_data,

    input  var logic [ADDRESS_BITS-1:0] read_address,
    output var logic [DATA_BITS-1:0]    read_data
);

    (* ram_style = "block" *) logic [DATA_BITS-1:0] memory [1 << ADDRESS_BITS];

    always_ff @(posedge clk) begin
        if (write_enable) begin
            memory[write_address] <= write_data;
        end
        read_data <= memory[read_address];
    end

endmodule

`default_nettype wire
