// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks order_tx frames against the ones built by make_test_vectors.py

`timescale 1ns / 1ps
`default_nettype none

module order_tx_tb;

    // Both clocks are nominally 161.13 MHz, but they drift past each other
    localparam realtime TX_CLOCK_PERIOD = 6.206ns;
    localparam realtime RX_CLOCK_PERIOD = 6.213ns;
    localparam int ORDER_COUNT = 2000;
    localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;
    localparam int NEVER = 99;
    // The trigger clears its commit 12 cycles after go, and leaves 16 cycles between two of them
    localparam int COMMIT_CLEARED = 12;
    localparam int SHORTEST_SPACING = 16;
    localparam int FRAME_WORDS = 8;

    // The fields and widths must match make_test_vectors.py
    typedef struct packed {
        logic [47:0]  destination_mac;
        logic [47:0]  source_mac;
        logic [31:0]  source_ip;
        logic [31:0]  exchange_ip;
        logic [31:0]  discard_ip;
        logic [15:0]  source_port;
        logic [15:0]  destination_port;
        logic [31:0]  price;
        logic [31:0]  shares;
        logic [31:0]  order_number;
        logic [31:0]  order_sequence;
        logic [479:0] exchange_frame;
        logic [479:0] discard_frame;
    } order_t;

    logic        clk = 1'b0;
    logic        rx_clk = 1'b0;
    logic        rst = 1'b1;
    logic [47:0] cfg_destination_mac = '0;
    logic [47:0] cfg_source_mac = '0;
    logic [31:0] cfg_source_ip = '0;
    logic [31:0] cfg_exchange_ip = '0;
    logic [31:0] cfg_discard_ip = '0;
    logic [15:0] cfg_source_port = '0;
    logic [15:0] cfg_destination_port = '0;
    logic [31:0] cfg_order_shares = '0;
    logic        s_go_toggle = 1'b0;
    logic        s_commit = 1'b0;
    logic [31:0] s_order_price = '0;
    logic [31:0] s_order_number = '0;
    logic [31:0] s_order_sequence = '0;
    logic [63:0] m_axis_tdata;
    logic [7:0]  m_axis_tkeep;
    logic        m_axis_tvalid;
    logic        m_axis_tready = 1'b1;
    logic        m_axis_tlast;
    logic        m_axis_tuser;
    logic        m_exchange_toggle;
    logic [31:0] cnt_exchange;
    logic [31:0] cnt_discard;
    logic [31:0] cnt_late_commit;
    logic [31:0] cnt_busy;

    order_tx dut (.*);

    always #(TX_CLOCK_PERIOD / 2) clk = ~clk;
    always #(RX_CLOCK_PERIOD / 2) rx_clk = ~rx_clk;

    order_t orders [ORDER_COUNT];
    order_t current_order;

    logic         random_ready = 1'b0;
    logic         price_may_be_old = 1'b0;
    // The word on which the MAC pauses, and for how many more cycles
    int           pause_word = 0;
    int           pause_cycles_left = 0;
    logic [479:0] received_frame;
    int           received_words = 0;
    int           exchange_frames = 0;
    int           discard_frames = 0;
    int           wrong_frames = 0;
    int           stream_errors = 0;
    int           toggle_errors = 0;
    logic         expected_exchange_toggle = 1'b0;
    logic         previous_waiting = 1'b0;
    logic         previous_mid_frame = 1'b0;
    logic [73:0]  previous_word;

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

    task automatic check_frame();
        if (received_frame === current_order.exchange_frame) begin
            exchange_frames++;
        end else if (received_frame === current_order.discard_frame) begin
            discard_frames++;
        end else begin
            wrong_frames++;
            if (!price_may_be_old && wrong_frames <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display("  FAIL  frame %h", received_frame);
                $display("        expected %h or its discard version",
                         current_order.exchange_frame);
            end
        end
    endtask

    // A word that waits must not change, and tvalid must never drop inside a frame
    always @(posedge clk) begin
        logic [73:0] this_word;
        this_word = {m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser};
        if (rst) begin
            received_words = 0;
            expected_exchange_toggle = 1'b0;
        end else begin
            // The toggle changes 1 cycle after an exchange address is first on the bus
            if (m_exchange_toggle !== expected_exchange_toggle) toggle_errors++;
            if (m_axis_tvalid && received_words == 3 && !previous_waiting
                && {<<8{m_axis_tdata}} === current_order.exchange_frame[479 - 3 * 64 -: 64]) begin
                expected_exchange_toggle = !expected_exchange_toggle;
            end
            if (previous_waiting && (!m_axis_tvalid || this_word !== previous_word)) begin
                stream_errors++;
            end
            if (previous_mid_frame && !m_axis_tvalid) stream_errors++;
            if (m_axis_tvalid && m_axis_tready) begin
                for (int column = 0; column < 8; column++) begin
                    if (m_axis_tkeep[column]) begin
                        received_frame = {received_frame[471:0], m_axis_tdata[8 * column +: 8]};
                    end
                end
                received_words++;
                if (m_axis_tkeep !== (received_words == 8 ? 8'h0F : 8'hFF)
                    || m_axis_tlast !== (received_words == 8) || m_axis_tuser !== 1'b0) begin
                    stream_errors++;
                end
                if (m_axis_tlast) begin
                    check_frame();
                    received_words = 0;
                end
            end
        end
        previous_waiting = m_axis_tvalid && !m_axis_tready && !rst;
        previous_mid_frame = received_words != 0;
        previous_word = this_word;
    end

    always @(negedge clk) begin
        m_axis_tready = !random_ready || $urandom_range(7) != 0;
        if (m_axis_tvalid && received_words == pause_word && pause_cycles_left > 0) begin
            m_axis_tready = 1'b0;
            pause_cycles_left--;
        end
    end

    task automatic wait_rx_cycles(input int cycle_count);
        repeat (cycle_count) @(negedge rx_clk);
    endtask

    // Send go, then commit some cycles later, and then leave time for the frame
    task automatic send_order(input int order_index, input int commit_delay,
                              input int price_delay = 2);
        apply_settings(order_index);
        wait_rx_cycles(4);
        s_go_toggle = !s_go_toggle;
        s_order_number = current_order.order_number;
        s_order_sequence = current_order.order_sequence;
        // The price means nothing before the trigger stores it
        s_order_price = price_may_be_old ? $urandom : 'x;
        for (int cycle = 0; cycle < 20; cycle++) begin
            // The trigger stores the price at most 2 cycles after go, unless it starts on the stock
            if (cycle == price_delay) s_order_price = current_order.price;
            s_commit = cycle >= commit_delay && cycle < COMMIT_CLEARED;
            wait_rx_cycles(1);
        end
    endtask

    task automatic apply_settings(input int order_index);
        current_order = orders[order_index];
        cfg_destination_mac = current_order.destination_mac;
        cfg_source_mac = current_order.source_mac;
        cfg_source_ip = current_order.source_ip;
        cfg_exchange_ip = current_order.exchange_ip;
        cfg_discard_ip = current_order.discard_ip;
        cfg_source_port = current_order.source_port;
        cfg_destination_port = current_order.destination_port;
        cfg_order_shares = current_order.shares;
    endtask

    // Two orders with the same contents, where the second go can come while a frame is being sent
    task automatic send_two_orders(input int order_index, input int cycles_between);
        apply_settings(order_index);
        s_order_price = current_order.price;
        s_order_number = current_order.order_number;
        s_order_sequence = current_order.order_sequence;
        wait_rx_cycles(4);
        s_go_toggle = !s_go_toggle;
        wait_rx_cycles(cycles_between);
        s_go_toggle = !s_go_toggle;
        wait_rx_cycles(30);
    endtask

    task automatic start_test();
        rst = 1'b1;
        s_go_toggle = 1'b0;
        s_commit = 1'b0;
        repeat (4) @(negedge clk);
        rst = 1'b0;
        exchange_frames = 0;
        discard_frames = 0;
        wrong_frames = 0;
        stream_errors = 0;
        toggle_errors = 0;
    endtask

    task automatic finish_test(input int expected_busy = 0);
        repeat (20) @(posedge clk);
        check_equal("frames that match neither version", wrong_frames, 0);
        check_equal("AXI-Stream errors", stream_errors, 0);
        check_equal("cycles with a wrong exchange toggle", toggle_errors, 0);
        check_equal("cnt_exchange", cnt_exchange, exchange_frames);
        check_equal("cnt_discard", cnt_discard, discard_frames);
        check_equal("cnt_busy", cnt_busy, expected_busy);
    endtask

    initial begin
        string directory;
        int    late_frames;
        if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/order_tx";
        $readmemh({directory, "/orders.hex"}, orders);
        if ($isunknown(orders[ORDER_COUNT-1])) $fatal(1, "Run make_test_vectors.py first");

        // Test 1, speculative send: a commit up to 2 cycles after go reaches the exchange
        for (int commit_delay = 0; commit_delay <= 2; commit_delay++) begin
            $display("Test 1: speculative send, commit %0d cycles after go", commit_delay);
            start_test();
            for (int index = 0; index < 500; index++) send_order(index, commit_delay);
            finish_test();
            check_equal("exchange frames", exchange_frames, 500);
            check_equal("cnt_late_commit", cnt_late_commit, 0);
        end

        // Test 2, speculative send: no commit means the discard address
        $display("Test 2: speculative send, no commit");
        start_test();
        for (int index = 0; index < 500; index++) send_order(index, NEVER);
        finish_test();
        check_equal("discard frames", discard_frames, 500);
        check_equal("cnt_late_commit", cnt_late_commit, 0);

        // Test 3, speculative send: a commit that is too late does not change the frame
        $display("Test 3: speculative send, commit too late");
        start_test();
        for (int index = 0; index < 500; index++) send_order(index, 6);
        finish_test();
        check_equal("discard frames", discard_frames, 500);
        check_equal("cnt_late_commit", cnt_late_commit, 500);

        // Test 4, AXI-Stream: random commit times while the MAC pauses the frame
        $display("Test 4: AXI-Stream, random commit times and pauses from the MAC");
        start_test();
        random_ready = 1'b1;
        late_frames = 0;
        for (int index = 0; index < ORDER_COUNT; index++) begin
            int commit_delay;
            int discards_before;
            commit_delay = $urandom_range(9);
            if (commit_delay == 9) commit_delay = NEVER;
            discards_before = discard_frames;
            send_order(index, commit_delay);
            wait_rx_cycles(10);
            if (commit_delay != NEVER) late_frames += discard_frames - discards_before;
        end
        finish_test();
        check_equal("frames sent", exchange_frames + discard_frames, ORDER_COUNT);
        check_equal("cnt_late_commit", cnt_late_commit, late_frames);

        // Test 5, AXI-Stream: a price that changes late must not change a word that waits
        $display("Test 5: AXI-Stream, the price changes while the MAC pauses the frame");
        start_test();
        random_ready = 1'b1;
        price_may_be_old = 1'b1;
        for (int index = 0; index < ORDER_COUNT; index++) begin
            send_order(index, NEVER, $urandom_range(12, 4));
            wait_rx_cycles(10);
        end
        repeat (20) @(posedge clk);
        // These frames go to the discard address, so their price may be the old or the new one
        check_equal("AXI-Stream errors", stream_errors, 0);
        check_equal("cnt_discard", cnt_discard, ORDER_COUNT);
        random_ready = 1'b0;
        price_may_be_old = 1'b0;

        // Test 6, AXI-Stream: one pause on each word, short and longer than the commit lasts
        $display("Test 6: AXI-Stream, one pause on each word");
        for (int word_index = 0; word_index < FRAME_WORDS; word_index++) begin
            logic is_before_address;
            is_before_address = word_index < 3;
            pause_word = word_index;

            // A pause of 5 cycles before the address word leaves time for a commit after 6 cycles
            start_test();
            for (int index = 0; index < 50; index++) begin
                pause_cycles_left = 5;
                send_order(index, 6);
                wait_rx_cycles(10);
            end
            finish_test();
            check_equal($sformatf("exchange frames, commit after 6, 5 cycles on word %0d",
                                  word_index), exchange_frames, is_before_address ? 50 : 0);
            check_equal("cnt_late_commit", cnt_late_commit, is_before_address ? 0 : 50);

            // After a pause of 40 cycles before the address word, the commit is already cleared
            start_test();
            for (int index = 0; index < 50; index++) begin
                pause_cycles_left = 40;
                send_order(index, 2);
                wait_rx_cycles(40);
            end
            finish_test();
            check_equal($sformatf("exchange frames, commit after 2, 40 cycles on word %0d",
                                  word_index), exchange_frames, is_before_address ? 0 : 50);
            check_equal("cnt_late_commit", cnt_late_commit, 0);
        end

        // Test 7, speculative send: a go during a frame is counted and sends nothing
        $display("Test 7: speculative send, a second go after 1 to 20 cycles");
        for (int cycles_between = 1; cycles_between <= 20; cycles_between++) begin
            start_test();
            for (int index = 0; index < 50; index++) send_two_orders(index, cycles_between);
            finish_test(100 - discard_frames);
            // Around 8 cycles the drift between the clocks decides if the frame has ended
            if (cycles_between < 7) check_equal("frames sent", discard_frames, 50);
            if (cycles_between > 8) check_equal("frames sent", discard_frames, 100);
        end

        // Test 8, speculative send: orders 16 cycles apart, where every second one is committed
        $display("Test 8: speculative send, closest spacing, every second order committed");
        start_test();
        apply_settings(0);
        s_order_price = current_order.price;
        s_order_number = current_order.order_number;
        s_order_sequence = current_order.order_sequence;
        wait_rx_cycles(4);
        for (int cycle = 0; cycle < 1000 * SHORTEST_SPACING; cycle++) begin
            if (cycle % SHORTEST_SPACING == 0) s_go_toggle = !s_go_toggle;
            s_commit = cycle / SHORTEST_SPACING % 2 == 0
                       && cycle % SHORTEST_SPACING inside {[2:COMMIT_CLEARED-1]};
            wait_rx_cycles(1);
        end
        finish_test();
        check_equal("exchange frames", exchange_frames, 500);
        check_equal("discard frames", discard_frames, 500);
        check_equal("cnt_late_commit", cnt_late_commit, 0);

        // Test 9, register control: a reset on every cycle of a frame leaves nothing behind
        $display("Test 9: register control, reset on every cycle of a frame");
        for (int cycles_after_go = 0; cycles_after_go < 14; cycles_after_go++) begin
            start_test();
            apply_settings(3);
            s_order_price = current_order.price;
            s_order_number = current_order.order_number;
            s_order_sequence = current_order.order_sequence;
            s_go_toggle = 1'b1;
            s_commit = 1'b1;
            repeat (cycles_after_go) @(negedge clk);
            // The next start_test forgets the wrong frames, so check them first
            check_equal("wrong frames before the reset", wrong_frames, 0);
            start_test();
            check_equal("tvalid after the reset", m_axis_tvalid, 0);
            send_order(4, 2);
            finish_test();
            check_equal("exchange frames after the reset", exchange_frames, 1);
        end

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
