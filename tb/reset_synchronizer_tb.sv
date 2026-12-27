// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks how reset_synchronizer starts and ends a reset

`timescale 1ns / 1ps
`default_nettype none

module reset_synchronizer_tb;

    localparam realtime CLOCK_PERIOD = 6.206ns;
    // This clock only places short pulses between two edges of clk
    localparam realtime PULSE_CLOCK_PERIOD = 0.5ns;

    logic clk = 1'b0;
    logic pulse_clk = 1'b0;
    logic async_rst = 1'b0;
    logic sync_rst;

    reset_synchronizer dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;
    always #(PULSE_CLOCK_PERIOD / 2) pulse_clk = ~pulse_clk;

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

    // The first edge sees the reset only if it did not wait for a clock edge to start
    task automatic check_release(input string check_name);
        int edges_in_reset;
        edges_in_reset = 0;
        repeat (6) begin
            @(posedge clk);
            if (sync_rst === 1'b1) edges_in_reset++;
        end
        check_equal({check_name, ", edges in reset after the release"}, edges_in_reset, 2);
        check_equal({check_name, ", reset at the end"}, sync_rst, 0);
    endtask

    initial begin
        int breaks_in_reset;

        // Test 1, register control: a reset starts before the next clock edge
        $display("Test 1: register control, start and end of a reset");
        repeat (4) @(negedge clk);
        async_rst = 1'b1;
        @(posedge clk);
        check_equal("reset at the first edge", sync_rst, 1);
        repeat (5) @(posedge clk);
        check_equal("reset while it is held", sync_rst, 1);
        @(negedge clk);
        async_rst = 1'b0;
        check_release("long reset");

        // Test 2, register control: a pulse that no clock edge sees still gives a whole reset
        $display("Test 2: register control, a pulse between two clock edges");
        repeat (20) begin
            @(negedge clk);
            @(negedge pulse_clk);
            async_rst = 1'b1;
            @(negedge pulse_clk);
            async_rst = 1'b0;
            check_release("short pulse");
        end

        // Test 3, register control: the reset comes back while its release is on the way
        $display("Test 3: register control, a new reset during the release");
        for (int edges_after_release = 0; edges_after_release < 4; edges_after_release++) begin
            @(negedge clk);
            async_rst = 1'b1;
            repeat (3) @(negedge clk);
            async_rst = 1'b0;
            repeat (edges_after_release) @(negedge clk);
            @(negedge pulse_clk);
            async_rst = 1'b1;
            @(negedge pulse_clk);
            async_rst = 1'b0;
            check_release($sformatf("new reset after %0d edges", edges_after_release));
        end

        // Test 4, register control: a reset that bounces gives one reset without a break
        $display("Test 4: register control, a reset that bounces");
        breaks_in_reset = 0;
        @(negedge clk);
        async_rst = 1'b1;
        repeat (200) begin
            repeat ($urandom_range(10, 1)) @(negedge pulse_clk);
            async_rst = !async_rst;
            if (sync_rst !== 1'b1) breaks_in_reset++;
        end
        async_rst = 1'b0;
        check_equal("times the reset ended early", breaks_in_reset, 0);
        @(negedge clk);
        @(negedge pulse_clk);
        async_rst = 1'b1;
        @(negedge pulse_clk);
        async_rst = 1'b0;
        check_release("bouncing reset");

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
