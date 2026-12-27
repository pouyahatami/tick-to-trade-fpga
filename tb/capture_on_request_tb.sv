// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks when capture_on_request copies its data and that the copy holds still

`timescale 1ns / 1ps
`default_nettype none

module capture_on_request_tb;

    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam realtime REQUEST_CLOCK_PERIOD = 10ns;
    localparam int DATA_BITS = 32;
    localparam int REQUEST_COUNT = 2000;
    // The histogram needs this many cycles to read the bin that was asked for
    localparam int SHORTEST_WAIT = 6;
    localparam int LONGEST_WAIT = 14;

    logic                 clk = 1'b0;
    logic                 request_clk = 1'b0;
    logic                 rst = 1'b1;
    logic                 request_toggle = 1'b0;
    logic                 done_toggle;
    logic [DATA_BITS-1:0] data = '0;
    logic [DATA_BITS-1:0] held_data;

    capture_on_request #(.DATA_BITS(DATA_BITS)) dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;
    always #(REQUEST_CLOCK_PERIOD / 2) request_clk = ~request_clk;
    // The data differs in every cycle, so the copy shows when it was taken
    always @(negedge clk) data = data + 32'd1;

    logic                 previous_done = 1'b0;
    logic [DATA_BITS-1:0] previous_data = '0;
    logic [DATA_BITS-1:0] previous_held_data = '0;
    logic [DATA_BITS-1:0] data_at_request = '0;
    int                   captures_seen = 0;
    int                   wrong_captures = 0;
    int                   wrong_waits = 0;
    int                   unasked_changes = 0;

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
        if (!rst) begin
            if (done_toggle !== previous_done) begin
                captures_seen++;
                if (held_data !== previous_data) wrong_captures++;
                if (held_data - data_at_request < SHORTEST_WAIT
                    || held_data - data_at_request > LONGEST_WAIT) wrong_waits++;
            end else if (held_data !== previous_held_data) begin
                unasked_changes++;
            end
        end
        previous_done = done_toggle;
        previous_data = data;
        previous_held_data = held_data;
    end

    task automatic send_request();
        @(negedge request_clk);
        data_at_request = data;
        request_toggle = !request_toggle;
        repeat ($urandom_range(20, 12)) @(negedge request_clk);
    endtask

    initial begin
        // Test 1, register control: nothing is copied without a request
        $display("Test 1: register control, no request");
        repeat (3) @(negedge clk);
        rst = 1'b0;
        repeat (50) @(posedge clk);
        check_equal("captures", captures_seen, 0);

        // Test 2, clock crossing: each request gives one copy, which then holds still
        $display("Test 2: clock crossing, one copy for each request");
        unasked_changes = 0;
        repeat (REQUEST_COUNT) send_request();
        check_equal("captures", captures_seen, REQUEST_COUNT);
        check_equal("copies that are not the data of that cycle", wrong_captures, 0);
        check_equal("copies taken too early or too late", wrong_waits, 0);
        check_equal("changes without a request", unasked_changes, 0);
        check_equal("done equals the request", done_toggle, request_toggle);

        // Test 3, register control: a reset clears done, so an answered request is answered again
        $display("Test 3: register control, a reset while the request is 1");
        if (!request_toggle) send_request();
        @(negedge clk);
        rst = 1'b1;
        repeat (2) @(posedge clk);
        check_equal("done in reset", done_toggle, 0);
        @(negedge clk);
        rst = 1'b0;
        repeat (20) @(posedge clk);
        check_equal("done after the reset", done_toggle, 1);

        // Test 4, clock crossing: a new request in the first cycle after done
        $display("Test 4: clock crossing, requests as close as the reader can make them");
        captures_seen = 0;
        wrong_captures = 0;
        wrong_waits = 0;
        unasked_changes = 0;
        repeat (500) begin
            @(negedge clk);
            data_at_request = data;
            request_toggle = !request_toggle;
            while (done_toggle !== request_toggle) @(negedge clk);
        end
        repeat (30) @(posedge clk);
        check_equal("captures", captures_seen, 500);
        check_equal("copies that are not the data of that cycle", wrong_captures, 0);
        check_equal("copies taken too early or too late", wrong_waits, 0);
        check_equal("changes without a request", unasked_changes, 0);

        // Test 5, register control: a 1-cycle reset on every cycle of a request
        $display("Test 5: register control, reset on every cycle of a request");
        for (int cycles_after_request = 0; cycles_after_request < 14; cycles_after_request++) begin
            @(negedge clk);
            request_toggle = 1'b0;
            rst = 1'b1;
            @(negedge clk);
            rst = 1'b0;
            repeat (15) @(negedge clk);
            request_toggle = 1'b1;
            repeat (cycles_after_request) @(negedge clk);
            // Both sides are reset, so the request is gone too
            rst = 1'b1;
            request_toggle = 1'b0;
            @(negedge clk);
            rst = 1'b0;
            // The reset itself takes done back to 0, which is not a copy
            @(negedge clk);
            captures_seen = 0;
            repeat (30) @(posedge clk);
            check_equal($sformatf("captures, reset after %0d cycles", cycles_after_request),
                        captures_seen, 0);
        end

        // Test 6, clock crossing: a request that is taken back early gives no copy
        $display("Test 6: clock crossing, a request taken back before it is done");
        captures_seen = 0;
        unasked_changes = 0;
        @(negedge clk);
        request_toggle = 1'b1;
        repeat (4) @(negedge clk);
        request_toggle = 1'b0;
        repeat (30) @(posedge clk);
        check_equal("captures", captures_seen, 0);
        check_equal("changes without a request", unasked_changes, 0);

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
