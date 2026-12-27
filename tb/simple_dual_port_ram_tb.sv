// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks simple_dual_port_ram against an array

`timescale 1ns / 1ps
`default_nettype none

module simple_dual_port_ram_tb;

    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam int ADDRESS_BITS = 6;
    localparam int DATA_BITS = 40;
    localparam int WORD_COUNT = 1 << ADDRESS_BITS;

    logic                    clk = 1'b0;
    logic                    write_enable = 1'b0;
    logic [ADDRESS_BITS-1:0] write_address = '0;
    logic [DATA_BITS-1:0]    write_data = '0;
    logic [ADDRESS_BITS-1:0] read_address = '0;
    logic [DATA_BITS-1:0]    read_data;

    simple_dual_port_ram #(.ADDRESS_BITS(ADDRESS_BITS), .DATA_BITS(DATA_BITS)) dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    logic [DATA_BITS-1:0] expected_memory [WORD_COUNT];
    logic [DATA_BITS-1:0] expected_read_data;
    logic                 is_filled = 1'b0;
    logic                 read_is_expected = 1'b0;
    int                   reads_checked = 0;
    int                   wrong_reads = 0;
    int                   same_address_reads = 0;

    int total_checks = 0;
    int failed_checks = 0;

    task automatic check_equal(input string check_name, input logic [31:0] actual,
                               input logic [31:0] expected);
        total_checks++;
        if (actual === expected) begin
            $display("  pass  %s: %0d", check_name, actual);
        end else begin
            failed_checks++;
            $display("  FAIL  %s: %0d, expected %0d", check_name, actual, expected);
        end
    endtask

    // A read in the same cycle as a write to its address gives the old word
    always @(posedge clk) begin
        if (read_is_expected) begin
            reads_checked++;
            if (read_data !== expected_read_data) wrong_reads++;
        end
        expected_read_data = expected_memory[read_address];
        read_is_expected = is_filled;
        if (is_filled && write_enable && write_address == read_address) same_address_reads++;
        if (write_enable) expected_memory[write_address] = write_data;
    end

    task automatic start_test();
        reads_checked = 0;
        wrong_reads = 0;
        same_address_reads = 0;
    endtask

    initial begin
        // Test 1, memory: every word keeps its own value
        $display("Test 1: memory, every address written and read");
        for (int address = 0; address < WORD_COUNT; address++) begin
            @(negedge clk);
            write_enable = 1'b1;
            write_address = ADDRESS_BITS'(address);
            write_data = {8'(address), $urandom};
        end
        @(negedge clk);
        write_enable = 1'b0;
        is_filled = 1'b1;
        start_test();
        for (int address = 0; address < WORD_COUNT; address++) begin
            read_address = ADDRESS_BITS'(address);
            @(negedge clk);
        end
        check_equal("wrong reads", wrong_reads, 0);
        check_equal("reads checked", reads_checked >= WORD_COUNT - 1, 1);

        // Test 2, memory: random traffic on few addresses, so reads and writes often meet
        $display("Test 2: memory, random reads and writes that often share an address");
        start_test();
        repeat (20000) begin
            @(negedge clk);
            write_enable = 1'($urandom);
            write_address = ADDRESS_BITS'($urandom_range(7));
            write_data = {8'($urandom), $urandom};
            read_address = ADDRESS_BITS'($urandom_range(7));
        end
        check_equal("wrong reads", wrong_reads, 0);
        check_equal("reads met a write to the same address", same_address_reads > 100, 1);

        // Test 3, memory: X on the write port while write_enable is 0 changes nothing
        $display("Test 3: memory, X on the address and the data of a write that is off");
        start_test();
        for (int cycle = 0; cycle < 4 * WORD_COUNT; cycle++) begin
            @(negedge clk);
            write_enable = 1'b0;
            write_address = 'x;
            write_data = 'x;
            read_address = ADDRESS_BITS'(cycle);
        end
        @(negedge clk);
        check_equal("wrong reads", wrong_reads, 0);

        // Test 4, memory: a write in every cycle, read back 1 cycle later, at both ends
        $display("Test 4: memory, first and last address, all 0 and all 1 bits, back to back");
        start_test();
        for (int cycle = 0; cycle < 100; cycle++) begin
            @(negedge clk);
            read_address = write_address;
            if (cycle == 0) read_address = '0;
            write_enable = 1'b1;
            write_address = cycle % 2 == 0 ? '1 : '0;
            write_data = cycle / 2 % 2 == 0 ? '1 : '0;
        end
        @(negedge clk);
        write_enable = 1'b0;
        @(negedge clk);
        check_equal("wrong reads", wrong_reads, 0);

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
