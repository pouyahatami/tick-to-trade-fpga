// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Counts how many cycles each order took from its last price byte to its exchange address

`default_nettype none

module latency_histogram
    import settings_pkg::*;
(
    input  var logic       clk,
    input  var logic       rst,

    input  var logic       commit,
    // This comes from the TX clock, which adds 2 to 3 cycles to every sample
    input  var logic       exchange_toggle,

    // This must come from a register in this clock domain, because it addresses a block RAM
    input  var logic [8:0] read_bin,
    output var histogram_t histogram
);

    // The commit is stored 2 cycles after the last price byte enters the design
    localparam logic [31:0] CYCLES_BEFORE_COMMIT = 32'd2;
    // order_tx changes exchange_toggle 1 cycle after the address goes on the bus
    localparam logic [31:0] CYCLES_AFTER_ADDRESS = 32'd1;
    localparam logic [31:0] BIN_COUNT = 32'd512;

    logic        exchange;
    logic        exchange_previous;
    logic        commit_previous;
    logic        measuring;
    logic [31:0] elapsed_cycles;
    logic        sample_ready;
    logic        sample_in_range;

    logic        clearing;
    logic [8:0]  clear_bin;
    logic        update_bin;
    logic [8:0]  updated_bin;
    logic        read_was_requested;
    logic [31:0] ram_read_data;

    synchronizer exchange_synchronizer (.*, .async_in(exchange_toggle), .sync_out(exchange));

    assign sample_ready = measuring && (exchange != exchange_previous);
    assign sample_in_range = (elapsed_cycles < BIN_COUNT);

    always_ff @(posedge clk) begin
        if (rst) begin
            exchange_previous <= 1'b0;
            commit_previous <= 1'b0;
            measuring <= 1'b0;
        end else begin
            exchange_previous <= exchange;
            commit_previous <= commit;
            if (commit && !commit_previous) begin
                measuring <= 1'b1;
            end else if (sample_ready) begin
                measuring <= 1'b0;
            end
        end
    end

    // elapsed_cycles counts to the cycle in which the exchange signal is seen
    always_ff @(posedge clk) begin
        if (commit && !commit_previous) begin
            elapsed_cycles <= CYCLES_BEFORE_COMMIT + 32'd1 - CYCLES_AFTER_ADDRESS;
        end else begin
            elapsed_cycles <= elapsed_cycles + 32'd1;
        end
    end

    // A sample reads its bin and writes it back one cycle later. Samples are 16 cycles apart
    always_ff @(posedge clk) begin
        if (rst) begin
            clearing <= 1'b1;
            clear_bin <= 9'd0;
            update_bin <= 1'b0;
        end else begin
            if (clearing) begin
                clearing <= (clear_bin != '1);
                clear_bin <= clear_bin + 9'd1;
            end
            update_bin <= sample_ready && sample_in_range && !clearing;
        end
    end

    always_ff @(posedge clk) begin
        updated_bin <= elapsed_cycles[8:0];
        read_was_requested <= !sample_ready;
        if (read_was_requested) begin
            histogram.bin_count <= ram_read_data;
        end
    end

    simple_dual_port_ram #(
        .ADDRESS_BITS(9),
        .DATA_BITS(32)
    ) bin_ram (
        .*,
        .write_enable(clearing || update_bin),
        .write_address(clearing ? clear_bin : updated_bin),
        .write_data(clearing ? 32'd0 : ram_read_data + 32'd1),
        .read_address(sample_ready ? elapsed_cycles[8:0] : read_bin),
        .read_data(ram_read_data)
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            histogram.samples <= 32'd0;
            histogram.minimum <= '1;
            histogram.maximum <= 32'd0;
            histogram.overflow <= 32'd0;
        end else if (sample_ready) begin
            histogram.samples <= histogram.samples + 32'd1;
            histogram.overflow <= histogram.overflow + 32'(!sample_in_range);
            if (elapsed_cycles < histogram.minimum) histogram.minimum <= elapsed_cycles;
            if (elapsed_cycles > histogram.maximum) histogram.maximum <= elapsed_cycles;
        end
    end

endmodule

`default_nettype wire
