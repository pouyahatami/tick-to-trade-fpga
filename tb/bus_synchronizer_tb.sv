// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks that bus_synchronizer passes whole values and only when told to

`timescale 1ns / 1ps
`default_nettype none

module bus_synchronizer_tb;

    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam realtime SENDER_CLOCK_PERIOD = 10ns;
    localparam int DATA_BITS = 32;
    localparam int CHANGE_COUNT = 5000;

    logic                 clk = 1'b0;
    logic                 sender_clk = 1'b0;
    logic                 rst = 1'b1;
    logic                 change_toggle = 1'b0;
    logic [DATA_BITS-1:0] async_data = '0;
    logic [DATA_BITS-1:0] sync_data;

    bus_synchronizer #(.DATA_BITS(DATA_BITS)) dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;
    always #(SENDER_CLOCK_PERIOD / 2) sender_clk = ~sender_clk;

    logic [DATA_BITS-1:0] old_value = '0;
    int                   mixed_values = 0;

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

    // The output may only ever show the value before the change or the one after it
    always @(posedge clk) begin
        if (!rst && sync_data !== old_value && sync_data !== async_data) mixed_values++;
    end

    initial begin
        int wrong_values;
        int slow_values;

        // Test 1, register control: reset clears the output
        $display("Test 1: register control, reset");
        async_data = $urandom;
        repeat (4) @(posedge clk);
        check_equal("output in reset", sync_data, 0);
        @(negedge clk);
        rst = 1'b0;

        // Test 2, clock crossing: a bus that changes without its toggle is ignored
        $display("Test 2: clock crossing, no change without the toggle");
        repeat (20) begin
            @(negedge sender_clk);
            async_data = $urandom;
        end
        @(posedge clk);
        check_equal("output", sync_data, 0);

        // Test 3, clock crossing: every announced value arrives whole, within 4 edges
        $display("Test 3: clock crossing, random values");
        wrong_values = 0;
        slow_values = 0;
        mixed_values = 0;
        repeat (CHANGE_COUNT) begin
            @(negedge sender_clk);
            old_value = sync_data;
            async_data = $urandom;
            change_toggle = !change_toggle;
            repeat (4) @(posedge clk);
            if (sync_data !== async_data) slow_values++;
            repeat ($urandom_range(3)) @(negedge sender_clk);
            if (sync_data !== async_data) wrong_values++;
        end
        check_equal("values that were not there at the fourth edge", slow_values, 0);
        check_equal("wrong values", wrong_values, 0);
        check_equal("cycles with a mixed value", mixed_values, 0);

        // Test 4, register control: a reset while the toggle is 1 loads the bus again
        $display("Test 4: register control, a reset while the toggle is 1");
        if (!change_toggle) begin
            @(negedge sender_clk);
            change_toggle = 1'b1;
        end
        @(negedge clk);
        rst = 1'b1;
        repeat (3) @(negedge clk);
        rst = 1'b0;
        repeat (5) @(posedge clk);
        check_equal("output after the reset", sync_data, async_data);

        // Test 5, register control: a 1-cycle reset on every cycle of a crossing
        $display("Test 5: register control, reset on every cycle of a crossing");
        for (int cycles_after_change = 0; cycles_after_change < 6; cycles_after_change++) begin
            for (int new_toggle = 0; new_toggle < 2; new_toggle++) begin
                @(negedge clk);
                rst = 1'b1;
                change_toggle = !new_toggle;
                @(negedge clk);
                rst = 1'b0;
                repeat (6) @(negedge clk);
                change_toggle = 1'(new_toggle);
                async_data = $urandom;
                old_value = '0;
                repeat (cycles_after_change) @(negedge clk);
                rst = 1'b1;
                @(negedge clk);
                rst = 1'b0;
                @(posedge clk);
                check_equal("output right after the reset", sync_data, 0);
                repeat (5) @(posedge clk);
                // The reset stands for a toggle of 0, so only a toggle of 1 loads the bus again
                check_equal($sformatf("output, reset %0d cycles after a change to %0d",
                                      cycles_after_change, new_toggle),
                            sync_data, new_toggle ? async_data : 0);
            end
        end

        // Test 6, clock crossing: every bit changes at once, and X between two changes
        $display("Test 6: clock crossing, all bits change, bus is X while it means nothing");
        wrong_values = 0;
        for (int change = 0; change < 200; change++) begin
            logic [DATA_BITS-1:0] sent_value;
            sent_value = change % 2 == 0 ? '1 : '0;
            @(negedge sender_clk);
            async_data = sent_value;
            change_toggle = !change_toggle;
            repeat (4) @(negedge sender_clk);
            async_data = 'x;
            repeat (4) @(posedge clk);
            if (sync_data !== sent_value) wrong_values++;
        end
        check_equal("wrong values", wrong_values, 0);

        // Test 7, clock crossing: a bus that changes without its toggle is ignored at both levels
        $display("Test 7: clock crossing, no change without the toggle at either level");
        for (int toggle_level = 0; toggle_level < 2; toggle_level++) begin
            logic [DATA_BITS-1:0] sent_value;
            @(negedge sender_clk);
            if (change_toggle !== 1'(toggle_level)) begin
                async_data = $urandom;
                change_toggle = 1'(toggle_level);
                repeat (4) @(negedge sender_clk);
            end
            sent_value = async_data;
            wrong_values = 0;
            repeat (20) begin
                @(negedge sender_clk);
                async_data = ~async_data;
                repeat (2) @(posedge clk);
                if (sync_data !== sent_value) wrong_values++;
            end
            check_equal($sformatf("changes without the toggle, toggle at %0d", toggle_level),
                        wrong_values, 0);
        end

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
