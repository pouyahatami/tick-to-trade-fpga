// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Block RAM with one write port and one read port that answers on the next cycle

module simple_dual_port_ram #(
    parameter int ADDRESS_BITS = 11,
    parameter int DATA_BITS = 32
) (
    input  logic                    clk,

    input  logic                    write_enable,
    input  logic [ADDRESS_BITS-1:0] write_address,
    input  logic [DATA_BITS-1:0]    write_data,

    input  logic [ADDRESS_BITS-1:0] read_address,
    output logic [DATA_BITS-1:0]    read_data
);

    (* ram_style = "block" *) logic [DATA_BITS-1:0] memory [1 << ADDRESS_BITS];

    always_ff @(posedge clk) begin
        if (write_enable) begin
            memory[write_address] <= write_data;
        end
        read_data <= memory[read_address];
    end

endmodule
