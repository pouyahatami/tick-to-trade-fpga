// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks the delay and reset of synchronizer, and that no change is lost

`timescale 1ns / 1ps
`default_nettype none

module synchronizer_tb;

    // The two 10 Gb/s clocks drift past each other
    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam realtime SENDER_CLOCK_PERIOD = 6.208ns;
    // This clock only places a short pulse between two edges of clk
    localparam realtime PULSE_CLOCK_PERIOD = 0.5ns;
    localparam int CHANGE_COUNT = 10000;

    logic clk = 1'b0;
    logic sender_clk = 1'b0;
    logic pulse_clk = 1'b0;
    logic rst = 1'b1;
    logic async_in = 1'b0;
    logic sync_out;

    synchronizer dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;
    always #(SENDER_CLOCK_PERIOD / 2) sender_clk = ~sender_clk;
    always #(PULSE_CLOCK_PERIOD / 2) pulse_clk = ~pulse_clk;

    logic previous_output = 1'b0;
    int   changes_seen = 0;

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

    always @(posedge clk) begin
        if (!rst && sync_out !== previous_output) changes_seen++;
        previous_output = sync_out;
    end

    // Change the input before one rising edge, and count the edges until the output follows
    task automatic check_delay(input logic new_value);
        int edge_count;
        @(negedge clk);
        async_in = new_value;
        edge_count = 0;
        do begin
            @(posedge clk);
            edge_count++;
        end while (sync_out !== new_value && edge_count < 10);
        check_equal($sformatf("edge that sees the change to %b", new_value), edge_count, 3);
    endtask

    initial begin
        int edges_until_high;

        // Test 1, register control: reset holds the output at 0 whatever the input is
        $display("Test 1: register control, reset");
        async_in = 1'b1;
        repeat (4) @(negedge clk);
        @(posedge clk);
        check_equal("output in reset", sync_out, 0);
        @(negedge clk);
        async_in = 1'b0;
        repeat (3) @(negedge clk);
        rst = 1'b0;

        // Test 2, clock crossing: the output follows after two registers
        $display("Test 2: clock crossing, delay of two registers");
        check_delay(1'b1);
        check_delay(1'b0);

        // Test 3, clock crossing: a value held for 2 sender cycles always arrives exactly once
        $display("Test 3: clock crossing, changes from a clock that drifts");
        repeat (5) @(posedge clk);
        changes_seen = 0;
        repeat (CHANGE_COUNT) begin
            @(negedge sender_clk);
            async_in = !async_in;
            repeat ($urandom_range(4, 1)) @(negedge sender_clk);
        end
        repeat (5) @(posedge clk);
        check_equal("changes seen", changes_seen, CHANGE_COUNT);

        // Test 4, clock crossing: a pulse of one cycle arrives as one cycle
        $display("Test 4: clock crossing, a pulse that one clock edge sees");
        @(negedge clk);
        async_in = 1'b0;
        repeat (5) @(negedge clk);
        changes_seen = 0;
        async_in = 1'b1;
        @(negedge clk);
        async_in = 1'b0;
        repeat (6) @(posedge clk);
        check_equal("changes seen", changes_seen, 2);

        // Test 5, clock crossing: a pulse between two clock edges is not seen at all
        $display("Test 5: clock crossing, a pulse that no clock edge sees");
        changes_seen = 0;
        @(negedge clk);
        @(negedge pulse_clk);
        async_in = 1'b1;
        @(negedge pulse_clk);
        async_in = 1'b0;
        repeat (6) @(posedge clk);
        check_equal("changes seen", changes_seen, 0);

        // Test 6, register control: a reset on every cycle of a crossing, with the input at 1
        $display("Test 6: register control, reset on every cycle of a crossing");
        for (int cycles_after_change = 0; cycles_after_change < 5; cycles_after_change++) begin
            @(negedge clk);
            async_in = 1'b0;
            repeat (4) @(negedge clk);
            async_in = 1'b1;
            repeat (cycles_after_change) @(negedge clk);
            rst = 1'b1;
            @(negedge clk);
            rst = 1'b0;
            edges_until_high = 0;
            do begin
                @(posedge clk);
                edges_until_high++;
            end while (sync_out !== 1'b1 && edges_until_high < 10);
            check_equal($sformatf("edge that sees the 1, reset after %0d cycles",
                                  cycles_after_change), edges_until_high, 3);
        end

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
