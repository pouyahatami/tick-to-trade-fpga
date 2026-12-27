// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks book_core after every operation written by make_test_vectors.py

`timescale 1ns / 1ps
`default_nettype none

module book_core_tb;

    import itch_pkg::*;

    // The RX clock of the 10 Gb/s MAC, 161.13 MHz
    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;
    localparam int LARGEST_SET = 200000;
    localparam int CLEAR_CYCLES = 4096;
    // Rising edges from the one that takes an operation to the one that sees its result
    localparam int RESULT_DELAY = 9;
    // Later operations can already have made the book stale when an earlier result is checked
    localparam int OPERATIONS_IN_FLIGHT = 5;

    // The fields and widths must match make_test_vectors.py
    typedef struct packed {
        logic        reset_before;
        operation_t  operation;
        logic        bid_valid;
        logic [31:0] bid_price;
        logic        ask_valid;
        logic [31:0] ask_price;
        book_stale_t stale_reasons;
    } step_t;

    logic        clk = 1'b0;
    logic        rst = 1'b1;
    logic [31:0] cfg_window_base = '0;
    logic        s_operation_valid = 1'b0;
    logic        s_operation_ready;
    operation_t  s_operation = '0;
    logic        m_bid_valid;
    logic [31:0] m_bid_price;
    logic        m_ask_valid;
    logic [31:0] m_ask_price;
    logic        m_book_ready;
    logic        m_settled;
    book_stale_t m_stale_reasons;

    book_core dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    step_t steps [LARGEST_SET];
    int    step_count;

    // The step being offered, and the steps whose results are still on the way
    int   driven_step = 0;
    int   taken_step[RESULT_DELAY];
    logic taken_valid[RESULT_DELAY] = '{default: 1'b0};

    // Drives X on the operation while its valid is 0
    logic drive_unknowns = 1'b0;

    int operations_checked = 0;
    int wrong_results = 0;
    int cycles_since_ready = 0;
    int operations_taken = 0;
    int slow_operations = 0;
    int wrong_settled = 0;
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

    function automatic logic goes_stale_soon(input int step_index);
        for (int next_step = step_index + 1; next_step <= step_index + OPERATIONS_IN_FLIGHT;
             next_step++) begin
            if (next_step >= step_count || steps[next_step].reset_before) return 1'b0;
            if (steps[next_step].stale_reasons != '0) return 1'b1;
        end
        return 1'b0;
    endfunction

    // Once the book is stale its prices no longer matter, only that it stays stale
    task automatic check_result(input int step_index);
        logic is_right;
        step_t step;
        step = steps[step_index];
        operations_checked++;
        if (step.stale_reasons != '0) begin
            is_right = (m_stale_reasons & step.stale_reasons) === step.stale_reasons;
        end else if (goes_stale_soon(step_index)) begin
            is_right = 1'b1;
        end else begin
            is_right = m_stale_reasons === '0 && m_bid_valid === step.bid_valid
                       && m_ask_valid === step.ask_valid
                       && (!step.bid_valid || m_bid_price === step.bid_price)
                       && (!step.ask_valid || m_ask_price === step.ask_price);
        end
        if (!is_right) begin
            wrong_results++;
            if (wrong_results <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display("  FAIL  operation %0d %p", step_index, step.operation);
                $display({"        bid=%b %0d ask=%b %0d stale=%b, ",
                          "expected bid=%b %0d ask=%b %0d stale=%b"},
                         m_bid_valid, m_bid_price, m_ask_valid, m_ask_price, m_stale_reasons,
                         step.bid_valid, step.bid_price, step.ask_valid, step.ask_price,
                         step.stale_reasons);
            end
        end
    endtask

    always @(posedge clk) begin
        logic is_taken;
        logic any_in_flight;
        is_taken = s_operation_valid && s_operation_ready && !rst;
        if (taken_valid[RESULT_DELAY-1] && !rst) check_result(taken_step[RESULT_DELAY-1]);

        any_in_flight = 1'b0;
        for (int delay = 0; delay < RESULT_DELAY - 1; delay++) any_in_flight |= taken_valid[delay];
        // A replace of an unknown order settles early, but that also makes the book stale
        if (m_book_ready === 1'b1 && !rst && m_stale_reasons === '0
            && m_settled !== !(any_in_flight || s_operation_valid)) wrong_settled++;

        // A replace may take 4 cycles, any other operation 2
        if (s_operation_valid && m_book_ready && !rst) cycles_since_ready++;
        if (is_taken) begin
            operations_taken++;
            if (cycles_since_ready > (s_operation.kind == REPLACE ? 4 : 2)) slow_operations++;
            cycles_since_ready = 0;
        end

        for (int delay = RESULT_DELAY - 1; delay > 0; delay--) begin
            taken_valid[delay] = taken_valid[delay-1] && !rst;
            taken_step[delay] = taken_step[delay-1];
        end
        taken_valid[0] = is_taken;
        taken_step[0] = driven_step;
    end

    task automatic send_idle_cycles(input int cycle_count);
        repeat (cycle_count) begin
            @(negedge clk);
            s_operation_valid = 1'b0;
            s_operation = {7{$urandom}};
            if (drive_unknowns) s_operation = 'x;
        end
    endtask

    // The reasons are compared exactly here, when nothing is on the way
    task automatic check_final_reasons(input int step_index);
        send_idle_cycles(RESULT_DELAY + 2);
        if (m_stale_reasons !== steps[step_index].stale_reasons) begin
            wrong_results++;
            $display("  FAIL  stale reasons after operation %0d: %b, expected %b", step_index,
                     m_stale_reasons, steps[step_index].stale_reasons);
        end
    endtask

    task automatic apply_reset(output int cycles_until_ready);
        @(negedge clk);
        rst = 1'b1;
        send_idle_cycles(2);
        rst = 1'b0;
        cycles_until_ready = 0;
        while (m_book_ready !== 1'b1) begin
            send_idle_cycles(1);
            cycles_until_ready++;
        end
    endtask

    task automatic send_step(input int step_index);
        @(negedge clk);
        s_operation_valid = 1'b1;
        s_operation = steps[step_index].operation;
        driven_step = step_index;
        // ready depends on registers and on the operation, so it is final before the next edge
        @(posedge clk);
        while (!s_operation_ready) @(posedge clk);
    endtask

    task automatic run_set(input string file_name, input logic random_gaps,
                           output logic file_found);
        string directory;
        string path;
        int    file_handle;
        int    unused_cycles;
        if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/book_core";
        path = {directory, "/", file_name};
        file_handle = $fopen({path, ".txt"}, "r");
        file_found = file_handle != 0;
        if (!file_found) return;
        if ($fscanf(file_handle, "%d %d", cfg_window_base, step_count) != 2
            || step_count > LARGEST_SET) $fatal(1, "%s.txt is malformed", path);
        $fclose(file_handle);
        $readmemh({path, ".hex"}, steps, 0, step_count - 1);

        apply_reset(unused_cycles);
        operations_checked = 0;
        wrong_results = 0;
        slow_operations = 0;
        operations_taken = 0;
        wrong_settled = 0;
        for (int step_index = 0; step_index < step_count; step_index++) begin
            if (steps[step_index].reset_before) begin
                check_final_reasons(step_index - 1);
                apply_reset(unused_cycles);
            end
            if (random_gaps && $urandom_range(1) == 0) send_idle_cycles($urandom_range(12, 1));
            send_step(step_index);
        end
        check_final_reasons(step_count - 1);
        check_equal("operations checked", operations_checked, step_count);
        check_equal($sformatf("wrong results of %0d", operations_checked), wrong_results, 0);
        check_equal("operations that took too many cycles", slow_operations, 0);
        check_equal("cycles where settled is wrong", wrong_settled, 0);
    endtask

    task automatic run_required_set(input string file_name, input logic random_gaps);
        logic file_found;
        run_set(file_name, random_gaps, file_found);
        if (!file_found) $fatal(1, "%s is missing. Run make_test_vectors.py first", file_name);
    endtask

    // A buy, and a replace that moves it up 1 cent
    task automatic make_reset_steps();
        operation_t operation;
        cfg_window_base = 32'd3000000;
        step_count = 2;
        operation = '0;
        operation.kind = ADD;
        operation.reference = 64'd1;
        operation.is_buy = 1'b1;
        operation.shares = 32'd100;
        operation.price = 32'd3200000;
        steps[0] = '0;
        steps[0].operation = operation;
        steps[0].bid_valid = 1'b1;
        steps[0].bid_price = operation.price;
        operation.kind = REPLACE;
        operation.new_reference = 64'd2;
        operation.price = 32'd3200100;
        steps[1] = steps[0];
        steps[1].operation = operation;
        steps[1].bid_price = operation.price;
    endtask

    // Reset for reset_cycles while the replace is on its way, then watch the empty book
    task automatic reset_during_replace(input int cycles_after_replace, input int reset_cycles,
                                        output int wrong_cycles);
        int cycles_until_ready;
        apply_reset(cycles_until_ready);
        send_step(0);
        @(negedge clk);
        s_operation = steps[1].operation;
        driven_step = 1;
        repeat (cycles_after_replace) begin
            @(posedge clk);
            if (s_operation_ready) begin
                @(negedge clk);
                s_operation_valid = 1'b0;
            end else begin
                @(negedge clk);
            end
        end
        rst = 1'b1;
        s_operation_valid = 1'b0;
        repeat (reset_cycles) @(negedge clk);
        rst = 1'b0;
        wrong_cycles = 0;
        repeat (CLEAR_CYCLES + 20) begin
            @(posedge clk);
            if ({m_bid_valid, m_ask_valid, m_stale_reasons} !== '0) wrong_cycles++;
        end
        // Reusing the reference fails if the old order is still in the table
        send_step(0);
        send_idle_cycles(RESULT_DELAY + 2);
    endtask

    initial begin
        logic day_found;
        int   cycles_until_ready;
        int   wrong_cycles;
        int   total_wrong_cycles;
        int   early_operations;

        // Test 1, register control: the tables are cleared after reset, and nothing is taken before
        $display("Test 1: register control, clearing the tables after reset");
        apply_reset(cycles_until_ready);
        check_equal("cycles until the book is ready", cycles_until_ready, CLEAR_CYCLES);
        check_equal("bid and ask valid", {m_bid_valid, m_ask_valid}, 0);
        check_equal("settled", m_settled, 1);

        // Test 2, order book: directed operations as fast as the book takes them
        $display("Test 2: order book, directed operations back to back");
        run_required_set("operations_directed", 1'b0);

        // Test 3, order book: a long random run back to back
        $display("Test 3: order book, long random run back to back");
        run_required_set("operations_random", 1'b0);

        // Test 4, order book: the random run again with random idle cycles
        $display("Test 4: order book, long random run with random idle cycles");
        run_required_set("operations_random", 1'b1);

        // Test 5, order book: SPY from the start of a real day, if it is present
        $display("Test 5: order book, SPY from the start of a real day");
        run_set("operations_day", 1'b0, day_found);
        if (!day_found) $display("  SKIP  operations_day.txt is not present");

        // Test 6, order book: smallest and largest fields, with the window at both ends
        $display("Test 6: order book, extreme fields, lowest and highest price window");
        run_required_set("operations_lowest_window", 1'b0);
        run_required_set("operations_highest_window", 1'b0);

        // Test 7, order book: X on the operation while its valid is 0
        $display("Test 7: order book, X on the operation between operations");
        drive_unknowns = 1'b1;
        run_required_set("operations_directed", 1'b1);
        drive_unknowns = 1'b0;

        // Test 8, register control: a reset on every cycle around a replace, short and long
        $display("Test 8: register control, reset while a replace is on its way");
        make_reset_steps();
        for (int reset_cycles = 1; reset_cycles <= 9; reset_cycles += 4) begin
            wrong_results = 0;
            total_wrong_cycles = 0;
            for (int cycles_after_replace = 0; cycles_after_replace < 14;
                 cycles_after_replace++) begin
                reset_during_replace(cycles_after_replace, reset_cycles, wrong_cycles);
                total_wrong_cycles += wrong_cycles;
            end
            check_equal($sformatf("cycles with something in the book after a %0d-cycle reset",
                                  reset_cycles), total_wrong_cycles, 0);
            check_equal("wrong results", wrong_results, 0);
            check_equal("cycles where settled is wrong", wrong_settled, 0);
        end

        // Test 9, register control: an operation that waits while the tables are cleared
        $display("Test 9: register control, an operation offered while the tables are cleared");
        send_idle_cycles(1);
        rst = 1'b1;
        send_idle_cycles(1);
        // A second reset in the middle of the clearing starts it again
        rst = 1'b0;
        send_idle_cycles(1000);
        rst = 1'b1;
        send_idle_cycles(1);
        rst = 1'b0;
        wrong_results = 0;
        s_operation_valid = 1'b1;
        s_operation = steps[0].operation;
        driven_step = 0;
        early_operations = operations_taken;
        cycles_until_ready = 0;
        @(posedge clk);
        while (!s_operation_ready) begin
            cycles_until_ready++;
            @(posedge clk);
        end
        check_equal("cycles until it is taken", cycles_until_ready, CLEAR_CYCLES);
        send_idle_cycles(RESULT_DELAY + 2);
        check_equal("operations taken", operations_taken - early_operations, 1);
        check_equal("wrong results", wrong_results, 0);
        check_equal("cycles where settled is wrong", wrong_settled, 0);

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
