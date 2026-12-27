// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Queues book operations and flags one that arrives while the queue is full

`default_nettype none

module op_fifo
    import itch_pkg::*;
(
    input  var logic       clk,
    input  var logic       rst,

    input  var logic       s_operation_valid,
    input  var operation_t s_operation,

    output var logic       m_operation_valid,
    input  var logic       m_operation_ready,
    output var operation_t m_operation,

    output var logic       overflow
);

    localparam int ADDRESS_BITS = 6;
    localparam int ENTRIES = 1 << ADDRESS_BITS;

    operation_t              entries [ENTRIES];
    logic [ADDRESS_BITS-1:0] write_address;
    logic [ADDRESS_BITS-1:0] read_address;
    logic [ADDRESS_BITS:0]   entry_count;
    logic                    is_empty;
    logic                    is_full;
    logic                    output_free;
    logic                    write_entry;
    logic                    read_entry;

    assign is_empty = (entry_count == '0);
    assign is_full = (entry_count == (ADDRESS_BITS+1)'(ENTRIES));
    assign output_free = !m_operation_valid || m_operation_ready;

    // An operation skips the queue when nothing is ahead of it, which saves a cycle
    assign read_entry = output_free && !is_empty;
    assign write_entry = s_operation_valid && !is_full && !(output_free && is_empty);

    always_ff @(posedge clk) begin
        if (write_entry) begin
            entries[write_address] <= s_operation;
        end
    end

    always_ff @(posedge clk) begin
        if (output_free) begin
            m_operation <= is_empty ? s_operation : entries[read_address];
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            write_address <= '0;
            read_address <= '0;
            entry_count <= '0;
            m_operation_valid <= 1'b0;
            overflow <= 1'b0;
        end else begin
            write_address <= write_address + ADDRESS_BITS'(write_entry);
            read_address <= read_address + ADDRESS_BITS'(read_entry);
            entry_count <= entry_count + (ADDRESS_BITS+1)'(write_entry)
                           - (ADDRESS_BITS+1)'(read_entry);
            if (output_free) begin
                m_operation_valid <= !is_empty || s_operation_valid;
            end
            overflow <= s_operation_valid && is_full;
        end
    end

endmodule

`default_nettype wire
