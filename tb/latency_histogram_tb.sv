// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks the counts, bins and limits of latency_histogram

`timescale 1ns / 1ps
`default_nettype none

module latency_histogram_tb;

    import settings_pkg::*;

    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam int BIN_COUNT = 512;
    // The price enters 2 cycles before the commit is stored. The address leaves 1 cycle before the
    // toggle changes, and the synchronizer adds 2 cycles here, because both signals share a clock
    localparam int CYCLES_ADDED = 2 - 1 + 2;
    localparam int COMMIT_CYCLES = 12;

    logic       clk = 1'b0;
    logic       rst = 1'b1;
    logic       commit = 1'b0;
    logic       exchange_toggle = 1'b0;
    logic [8:0] read_bin = '0;
    histogram_t histogram;

    latency_histogram dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    // The value of the bin that is being read may only stay or go up by 1
    logic        watch_bin = 1'b0;
    logic [31:0] previous_bin_count = '0;
    int          wrong_steps = 0;

    always @(posedge clk) begin
        if (watch_bin && histogram.bin_count !== previous_bin_count
            && histogram.bin_count !== previous_bin_count + 32'd1) wrong_steps++;
        previous_bin_count = histogram.bin_count;
    end

    int expected_bins [BIN_COUNT];
    int expected_samples = 0;
    int expected_minimum = 0;
    int expected_maximum = 0;
    int expected_overflow = 0;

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

    task automatic start_test();
        @(negedge clk);
        rst = 1'b1;
        commit = 1'b0;
        exchange_toggle = 1'b0;
        repeat (3) @(negedge clk);
        rst = 1'b0;
        repeat (BIN_COUNT + 5) @(negedge clk);
        foreach (expected_bins[bin]) expected_bins[bin] = 0;
        expected_samples = 0;
        expected_minimum = -1;
        expected_maximum = 0;
        expected_overflow = 0;
    endtask

    // The commit is stored at one edge, and the toggle changes toggle_delay edges later
    task automatic send_order(input int toggle_delay);
        int latency;
        for (int cycle = 0; cycle <= toggle_delay || cycle < 20; cycle++) begin
            @(negedge clk);
            commit = cycle < COMMIT_CYCLES;
            if (cycle == toggle_delay) exchange_toggle = !exchange_toggle;
        end
        repeat (4) @(negedge clk);
        latency = toggle_delay + CYCLES_ADDED;
        expected_samples++;
        if (latency < BIN_COUNT) expected_bins[latency]++; else expected_overflow++;
        if (expected_minimum < 0 || latency < expected_minimum) expected_minimum = latency;
        if (latency > expected_maximum) expected_maximum = latency;
    endtask

    task automatic check_histogram();
        int wrong_bins;
        wrong_bins = 0;
        for (int bin = 0; bin < BIN_COUNT; bin++) begin
            @(negedge clk);
            read_bin = 9'(bin);
            repeat (4) @(posedge clk);
            if (histogram.bin_count !== expected_bins[bin]) wrong_bins++;
        end
        check_equal("wrong bins", wrong_bins, 0);
        check_equal("samples", histogram.samples, expected_samples);
        check_equal("minimum", histogram.minimum, expected_minimum);
        check_equal("maximum", histogram.maximum, expected_maximum);
        check_equal("overflow", histogram.overflow, expected_overflow);
    endtask

    initial begin
        // Test 1, histogram: one sample goes to the bin of its latency
        $display("Test 1: histogram, one sample");
        start_test();
        send_order(4);
        check_histogram();

        // Test 2, histogram: random latencies, with another bin being read all the time
        $display("Test 2: histogram, random latencies while bins are read");
        start_test();
        repeat (1000) begin
            read_bin = 9'($urandom);
            send_order($urandom_range(15, 1));
        end
        check_histogram();

        // Test 3, histogram: the last bin, and the first latencies past it
        $display("Test 3: histogram, latencies around the last bin");
        start_test();
        for (int latency = BIN_COUNT - 2; latency < BIN_COUNT + 2; latency++) begin
            send_order(latency - CYCLES_ADDED);
        end
        check_histogram();

        // Test 4, histogram: an address without a commit is not a sample
        $display("Test 4: histogram, a toggle without a commit");
        start_test();
        send_order(4);
        @(negedge clk);
        exchange_toggle = !exchange_toggle;
        repeat (10) @(negedge clk);
        check_histogram();

        // Test 5, register control: a reset clears every bin that the tests above have used
        $display("Test 5: register control, reset clears the bins");
        start_test();
        check_histogram();

        // Test 6, histogram: a commit that came too late has no address, so the next one counts
        $display("Test 6: histogram, a commit without an address");
        start_test();
        @(negedge clk);
        commit = 1'b1;
        repeat (COMMIT_CYCLES) @(negedge clk);
        commit = 1'b0;
        repeat (30) @(negedge clk);
        send_order(5);
        check_histogram();

        // Test 7, histogram: the bin that is being read gets every sample
        $display("Test 7: histogram, reading the bin that is counting");
        start_test();
        @(negedge clk);
        read_bin = 9'(6 + CYCLES_ADDED);
        repeat (5) @(negedge clk);
        watch_bin = 1'b1;
        repeat (200) send_order(6);
        watch_bin = 1'b0;
        check_equal("steps that are not 0 or 1", wrong_steps, 0);
        check_equal("bin that was read", histogram.bin_count, 200);
        check_histogram();

        // Test 8, register control: a 1-cycle reset on every cycle of a measurement
        $display("Test 8: register control, reset during a measurement");
        for (int cycles_after_commit = 0; cycles_after_commit < 14; cycles_after_commit++) begin
            start_test();
            commit = 1'b1;
            for (int cycle = 0; cycle < cycles_after_commit; cycle++) begin
                @(negedge clk);
                if (cycle == 5) exchange_toggle = 1'b1;
            end
            rst = 1'b1;
            commit = 1'b0;
            exchange_toggle = 1'b0;
            @(negedge clk);
            rst = 1'b0;
            // An address that belongs to no commit must not end the old measurement
            repeat (5) @(negedge clk);
            exchange_toggle = 1'b1;
            repeat (BIN_COUNT + 5) @(negedge clk);
            check_equal($sformatf("samples, reset after %0d cycles", cycles_after_commit),
                        histogram.samples, 0);
        end
        check_histogram();

        // Test 9, histogram: the shortest and longest time that a commit can wait for its address
        $display("Test 9: histogram, shortest latency and one far past the last bin");
        start_test();
        send_order(0);
        send_order(5000);
        check_histogram();

        // Test 10, register control: a commit that is already 1 in the first cycle after a reset
        $display("Test 10: register control, commit during a reset and right after it");
        start_test();
        // The commit starts 1 cycle early, so that the reset has a stored 1 to clear
        @(negedge clk);
        commit = 1'b1;
        @(negedge clk);
        rst = 1'b1;
        repeat (3) @(negedge clk);
        rst = 1'b0;
        repeat (4) @(negedge clk);
        exchange_toggle = 1'b1;
        repeat (5) @(negedge clk);
        commit = 1'b0;
        repeat (BIN_COUNT + 5) @(negedge clk);
        check_equal("samples", histogram.samples, 1);
        check_equal("minimum", histogram.minimum, 4 + CYCLES_ADDED);
        check_equal("maximum", histogram.maximum, 4 + CYCLES_ADDED);

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
