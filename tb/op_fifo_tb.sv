// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks op_fifo against a SystemVerilog queue

`timescale 1ns / 1ps
`default_nettype none

module op_fifo_tb;

    import itch_pkg::*;

    // The RX clock of the 10 Gb/s MAC, 161.13 MHz
    localparam realtime CLOCK_PERIOD = 6.206ns;
    // 64 in the memory and one in the output register
    localparam int CAPACITY = 65;

    logic       clk = 1'b0;
    logic       rst = 1'b1;
    logic       s_operation_valid = 1'b0;
    operation_t s_operation = '0;
    logic       m_operation_valid;
    logic       m_operation_ready = 1'b0;
    operation_t m_operation;
    logic       overflow;

    op_fifo dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    // Drives X on everything the design must not look at
    logic       drive_unknowns = 1'b0;

    operation_t expected_queue[$];
    logic       expected_overflow = 1'b0;
    int         largest_queue = 0;
    int         operations_received = 0;
    int         overflows_seen = 0;
    int         mismatched_cycles = 0;
    int         total_checks = 0;
    int         failed_checks = 0;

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

    // An operation must be offered on the cycle after it arrives if nothing is ahead of it
    always @(posedge clk) begin
        logic is_full;
        if (m_operation_valid !== (expected_queue.size() > 0) || overflow !== expected_overflow
            || (expected_queue.size() > 0 && m_operation !== expected_queue[0])) begin
            if (!rst) mismatched_cycles++;
        end
        if (overflow === 1'b1) overflows_seen++;
        // A place that frees up in this cycle can only be used from the next one
        is_full = expected_queue.size() == CAPACITY;
        expected_overflow = !rst && s_operation_valid && is_full;
        if (rst) begin
            expected_queue.delete();
        end else begin
            if (expected_queue.size() > 0 && m_operation_ready) begin
                void'(expected_queue.pop_front());
                operations_received++;
            end
            if (s_operation_valid && !is_full) expected_queue.push_back(s_operation);
            if (expected_queue.size() > largest_queue) largest_queue = expected_queue.size();
        end
    end

    task automatic run_cycles(input int cycle_count, input int arrival_percent,
                              input int ready_percent);
        repeat (cycle_count) begin
            @(negedge clk);
            s_operation_valid = $urandom_range(99) < arrival_percent;
            s_operation = {7{$urandom}};
            m_operation_ready = $urandom_range(99) < ready_percent;
            if (drive_unknowns && !s_operation_valid) s_operation = 'x;
            if (drive_unknowns && !m_operation_valid) m_operation_ready = 1'bx;
        end
    endtask

    task automatic start_test();
        run_cycles(1, 0, 0);
        rst = 1'b1;
        run_cycles(2, 50, 50);
        rst = 1'b0;
        s_operation_valid = 1'b0;
        largest_queue = 0;
        operations_received = 0;
        overflows_seen = 0;
        mismatched_cycles = 0;
    endtask

    initial begin
        // Test 1, queue: one operation at a time is passed on after 1 cycle
        $display("Test 1: queue, operations that never wait");
        start_test();
        run_cycles(1000, 100, 100);
        run_cycles(3, 0, 100);
        check_equal("operations received", operations_received, 1000);
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 2, queue: fill it to the last place, then empty it
        $display("Test 2: queue, filled to the last place and emptied");
        start_test();
        run_cycles(CAPACITY, 100, 0);
        run_cycles(3, 0, 0);
        check_equal("largest queue", largest_queue, CAPACITY);
        check_equal("overflows", overflows_seen, 0);
        run_cycles(CAPACITY + 3, 0, 100);
        check_equal("operations received", operations_received, CAPACITY);
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 3, queue: one operation too many is flagged and the others survive
        $display("Test 3: queue, one operation too many");
        start_test();
        run_cycles(CAPACITY + 1, 100, 0);
        run_cycles(3, 0, 0);
        check_equal("overflows", overflows_seen, 1);
        run_cycles(CAPACITY + 3, 0, 100);
        check_equal("operations received", operations_received, CAPACITY);
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 4, queue: random arrivals, first faster and then slower than the reader
        $display("Test 4: queue, random arrivals around full and around empty");
        start_test();
        repeat (20) begin
            run_cycles(1000, 60, 50);
            run_cycles(1000, 40, 50);
        end
        check_equal("cycles with a wrong output", mismatched_cycles, 0);
        check_equal("queue was full", largest_queue, CAPACITY);

        // Test 5, queue: an operation that arrives as a full queue gives one up is still lost
        $display("Test 5: queue, arrivals and departures in the same cycle while full");
        start_test();
        run_cycles(CAPACITY, 100, 0);
        run_cycles(100, 100, 100);
        run_cycles(CAPACITY + 3, 0, 100);
        check_equal("overflows", overflows_seen, 1);
        check_equal("operations received", operations_received, CAPACITY + 99);
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 6, queue: many operations too many, then a long wait at full
        $display("Test 6: queue, 100 operations too many and a long wait");
        start_test();
        run_cycles(CAPACITY + 100, 100, 0);
        run_cycles(500, 0, 0);
        check_equal("overflows", overflows_seen, 100);
        run_cycles(CAPACITY + 3, 0, 100);
        check_equal("operations received", operations_received, CAPACITY);
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 7, register control: a 1-cycle reset at every fill, while an operation arrives
        $display("Test 7: register control, 1-cycle reset at every fill of the queue");
        start_test();
        for (int fill = 0; fill <= CAPACITY + 1; fill++) begin
            run_cycles(fill, 100, 0);
            run_cycles(1, 100, fill % 2 * 100);
            rst = 1'b1;
            run_cycles(1, fill / 2 % 2 * 100, 100);
            rst = 1'b0;
            run_cycles(3, 0, 100);
        end
        check_equal("cycles with a wrong output", mismatched_cycles, 0);

        // Test 8, queue: X on the operation while its valid is 0, and on ready while nothing waits
        $display("Test 8: queue, X on inputs without meaning");
        drive_unknowns = 1'b1;
        start_test();
        repeat (10) begin
            run_cycles(500, 60, 50);
            run_cycles(500, 20, 50);
        end
        check_equal("cycles with a wrong output", mismatched_cycles, 0);
        drive_unknowns = 1'b0;

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
