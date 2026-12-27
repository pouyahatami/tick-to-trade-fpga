// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that replays packets through the whole design and compares the book and the orders

`timescale 1ns / 1ps
`default_nettype none

module tick_to_trade_core_tb;

    import itch_pkg::*;
    import settings_pkg::*;

    // Both clocks are nominally 161.13 MHz, but they drift past each other. Half of each period
    // must be a whole number of picoseconds, or the simulator rounds the difference away
    localparam realtime RX_CLOCK_PERIOD = 6.206ns;
    localparam realtime TX_CLOCK_PERIOD = 6.208ns;
    localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;
    // Rising edges from the one where the book takes an operation to the one that sees its result
    localparam int RESULT_DELAY = 9;
    // The Ethernet checksum, preamble and shortest pause between frames take 3 words
    localparam int LINE_RATE_GAP = 3;
    localparam int WIDE_GAP = 40;
    localparam logic [31:0] EXCHANGE_IP = 32'hC0A80A02;
    localparam logic [31:0] DISCARD_IP = 32'hAC101E9A;
    localparam logic [31:0] ORDER_SHARES = 32'd100;

    // The records of make_test_vectors.py
    typedef struct packed {
        logic [63:0] tdata;
        logic [7:0]  tkeep;
        logic [4:0]  unused;
        logic        reset_before;
        logic        bad_frame;
        logic        is_last;
    } word_t;

    typedef struct packed {
        logic [15:0] run_number;
        logic [4:0]  unused;
        logic        is_stale;
        logic        bid_valid;
        logic        ask_valid;
        logic [31:0] bid_price;
        logic [31:0] ask_price;
    } operation_record_t;

    typedef struct packed {
        logic [15:0] run_number;
        logic [6:0]  unused;
        logic        is_committed;
        logic [31:0] price;
        logic [31:0] sequence_number;
    } order_record_t;

    logic         rx_clk = 1'b0;
    logic         rx_rst = 1'b1;
    logic         tx_clk = 1'b0;
    logic         tx_rst = 1'b1;
    logic [63:0]  s_axis_tdata = '0;
    logic [7:0]   s_axis_tkeep = '0;
    logic         s_axis_tvalid = 1'b0;
    logic         s_axis_tlast = 1'b0;
    logic         s_axis_tuser = 1'b0;
    logic [63:0]  m_axis_tdata;
    logic [7:0]   m_axis_tkeep;
    logic         m_axis_tvalid;
    logic         m_axis_tready = 1'b1;
    logic         m_axis_tlast;
    logic         m_axis_tuser;
    rx_settings_t cfg_rx = '0;
    tx_settings_t cfg_tx = '0;
    logic [31:0]  cfg_order_shares = ORDER_SHARES;
    logic         cfg_armed = 1'b1;
    logic         cfg_kill = 1'b0;
    logic         halted;
    logic         book_ready;
    logic         stale;
    feed_stale_t  feed_stale_reasons;
    book_stale_t  book_stale_reasons;
    logic         bid_valid;
    logic [31:0]  bid_price;
    logic         ask_valid;
    logic [31:0]  ask_price;
    logic         commit;
    logic         exchange_toggle;
    rx_counters_t rx_counters;
    tx_counters_t tx_counters;

    tick_to_trade_core dut (.*);

    always #(RX_CLOCK_PERIOD / 2) rx_clk = ~rx_clk;
    always #(TX_CLOCK_PERIOD / 2) tx_clk = ~tx_clk;

    // Drives X on the packet inputs while tvalid is 0
    logic drive_unknowns = 1'b0;

    int words_file;
    int operations_file;
    int orders_file;
    int run_number = -1;

    operation_record_t next_operation;
    order_record_t     next_order;

    // Whether the design was still sure of the book when it took each operation
    logic [RESULT_DELAY-1:0] taken = '0;
    operation_record_t       taken_record[RESULT_DELAY];
    int                      operations_checked = 0;
    int                      wrong_operations = 0;
    int                      operations_after_stale = 0;

    logic [63:0] order_words[8];
    int          order_word_count = 0;
    int          exchange_frames = 0;
    int          discard_frames = 0;
    int          wrong_orders = 0;
    int          orders_not_started = 0;
    int          orders_not_committed = 0;
    int          unexplained_orders = 0;
    int          cut_off_orders = 0;

    // The messages for which the trigger skipped a frame, or found the book still changing
    logic        was_skipped[logic [31:0]];
    logic        was_unsettled[logic [31:0]];

    // Counters start again at each reset, so their totals over all runs are kept here
    rx_counters_t rx_totals = '0;
    tx_counters_t tx_totals = '0;
    int           stale_runs = 0;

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

    // Not every simulator can read a file into a struct, so each record goes through an array
    logic [7:0] record_bytes[11];

    task automatic read_next_operation();
        if ($fread(record_bytes, operations_file) != 11) $fatal(1, "The operations end too early");
        for (int index = 0; index < 11; index++) begin
            next_operation = {next_operation[79:0], record_bytes[index]};
        end
    endtask

    task automatic read_next_order();
        if ($fread(record_bytes, orders_file) != 11) $fatal(1, "The orders end too early");
        for (int index = 0; index < 11; index++) begin
            next_order = {next_order[79:0], record_bytes[index]};
        end
    endtask

    // The model must agree on both best prices after every operation, as long as neither is stale
    task automatic check_operation(input operation_record_t expected);
        operations_checked++;
        if (stale || expected.is_stale) begin
            operations_after_stale++;
        end else if (bid_valid !== expected.bid_valid || ask_valid !== expected.ask_valid
                     || (bid_valid && bid_price !== expected.bid_price)
                     || (ask_valid && ask_price !== expected.ask_price)) begin
            wrong_operations++;
            if (wrong_operations <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display({"  FAIL  run %0d operation %0d: bid=%b %0d ask=%b %0d, ",
                          "expected bid=%b %0d ask=%b %0d"},
                         run_number, operations_checked, bid_valid, bid_price, ask_valid,
                         ask_price, expected.bid_valid, expected.bid_price, expected.ask_valid,
                         expected.ask_price);
            end
        end
    endtask

    always @(posedge rx_clk) begin
        if (rx_rst) begin
            taken = '0;
        end else begin
            if (taken[RESULT_DELAY-1]) check_operation(taken_record[RESULT_DELAY-1]);
            for (int delay = RESULT_DELAY - 1; delay > 0; delay--) begin
                taken_record[delay] = taken_record[delay-1];
            end
            taken = {taken[RESULT_DELAY-2:0], 1'b0};
            if (dut.queued_valid && dut.queued_ready) begin
                // A message that was cut off can add an operation that the model does not have
                if (next_operation.run_number == 16'(run_number)) begin
                    taken[0] = 1'b1;
                    taken_record[0] = next_operation;
                    read_next_operation();
                end else if (!stale) begin
                    wrong_operations++;
                    $display("  FAIL  run %0d has an operation the model does not have",
                             run_number);
                end
            end
        end
    end

    always @(posedge rx_clk) begin
        if (rx_rst) begin
            was_skipped.delete();
            was_unsettled.delete();
        end else begin
            if (dut.trigger.start_now && dut.trigger.may_send && !dut.trigger.spacing_allows) begin
                was_skipped[dut.trigger.s_message_sequence] = 1'b1;
            end
            if (dut.trigger.price_arrives && !dut.trigger.book_is_final) begin
                was_unsettled[dut.trigger.s_message_sequence] = 1'b1;
            end
        end
    end

    // A committed order of the model may only be missing for a reason that a counter shows
    task automatic explain_missing_order(input order_record_t order);
        if (order.is_committed && !stale && was_skipped.exists(order.sequence_number) == 0
            && was_unsettled.exists(order.sequence_number) == 0) begin
            unexplained_orders++;
            if (unexplained_orders <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display("  FAIL  run %0d, order for message %0d is missing for no reason",
                         run_number, order.sequence_number);
            end
        end
    endtask

    task automatic report_wrong_order(input string problem, input logic [31:0] sequence_number);
        wrong_orders++;
        if (wrong_orders <= LARGEST_FAILURE_COUNT_PRINTED) begin
            $display("  FAIL  run %0d, order for message %0d: %s", run_number, sequence_number,
                     problem);
        end
    endtask

    // The model has no clock, so it can only have more orders than the design, or commit more
    task automatic check_order();
        logic [31:0] destination_ip;
        logic [31:0] price;
        logic [31:0] shares;
        logic [31:0] sequence_number;
        logic        to_exchange;
        destination_ip = {order_words[3][15:0], order_words[4][63:48]};
        price = order_words[5][31:0];
        shares = order_words[6][63:32];
        sequence_number = order_words[7][63:32];
        to_exchange = destination_ip == EXCHANGE_IP;
        if (to_exchange) exchange_frames++; else discard_frames++;
        if (!to_exchange && destination_ip != DISCARD_IP) begin
            report_wrong_order("unknown destination", sequence_number);
        end
        while (next_order.run_number == 16'(run_number)
               && next_order.sequence_number < sequence_number) begin
            orders_not_started++;
            explain_missing_order(next_order);
            read_next_order();
        end
        if (next_order.run_number != 16'(run_number)
            || next_order.sequence_number != sequence_number) begin
            // A message cut off after its shares has started a frame, which must be discarded
            if (stale && !to_exchange) cut_off_orders++;
            else report_wrong_order("the model has no such order", sequence_number);
        end else begin
            if (to_exchange && !next_order.is_committed) begin
                report_wrong_order("sent to the exchange, but the model discards it",
                                   sequence_number);
            end else if (to_exchange && (price != next_order.price || shares != ORDER_SHARES)) begin
                report_wrong_order("wrong price or shares", sequence_number);
            end
            if (!to_exchange && next_order.is_committed) begin
                orders_not_committed++;
                explain_missing_order(next_order);
            end
            read_next_order();
        end
    endtask

    always @(posedge tx_clk) begin
        if (tx_rst) begin
            order_word_count = 0;
        end else if (m_axis_tvalid && m_axis_tready) begin
            order_words[order_word_count % 8] = {<<8{m_axis_tdata}};
            order_word_count++;
            if (m_axis_tlast) begin
                if (order_word_count != 8) report_wrong_order("wrong length", 0);
                check_order();
                order_word_count = 0;
            end
        end
    end

    // The MAC takes a word in 32 of every 33 cycles
    int tx_cycle = 0;
    always @(negedge tx_clk) begin
        tx_cycle = (tx_cycle + 1) % 33;
        m_axis_tready = tx_cycle != 0;
    end

    task automatic send_idle_cycles(input int cycle_count);
        repeat (cycle_count) begin
            @(negedge rx_clk);
            s_axis_tvalid = 1'b0;
            if (drive_unknowns) begin
                {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser} = 'x;
            end
        end
    endtask

    // Orders and operations that the model has and the design never made are counted here
    task automatic finish_run();
        send_idle_cycles(100);
        while (next_order.run_number == 16'(run_number)) begin
            orders_not_started++;
            explain_missing_order(next_order);
            read_next_order();
        end
        while (next_operation.run_number == 16'(run_number)) begin
            wrong_operations++;
            read_next_operation();
        end
        rx_totals.go += rx_counters.go;
        rx_totals.commit += rx_counters.commit;
        rx_totals.skipped += rx_counters.skipped;
        rx_totals.unsettled += rx_counters.unsettled;
        rx_totals.rate_blocked += rx_counters.rate_blocked;
        rx_totals.escaped += rx_counters.escaped;
        rx_totals.match += rx_counters.match;
        tx_totals.exchange += tx_counters.exchange;
        tx_totals.discard += tx_counters.discard;
        tx_totals.late_commit += tx_counters.late_commit;
        tx_totals.busy += tx_counters.busy;
        stale_runs += int'(stale);
    endtask

    task automatic start_run();
        send_idle_cycles(1);
        rx_rst = 1'b1;
        tx_rst = 1'b1;
        send_idle_cycles(4);
        rx_rst = 1'b0;
        tx_rst = 1'b0;
        run_number++;
        send_idle_cycles(2);
        while (!book_ready) send_idle_cycles(1);
    endtask

    task automatic run_set(input string set_name, input int gap_between_frames,
                           output logic set_found, input int new_start_delay = -1);
        string directory;
        word_t word;
        int    settings_file;
        logic [7:0] word_bytes[10];
        logic [31:0] feed_ip, feed_port, stock_number, window_base, start_point, start_delay;
        int    words_since_pause;
        int    frames_sent;
        if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/tick_to_trade";
        directory = {directory, "/", set_name};
        settings_file = $fopen({directory, "/settings.txt"}, "r");
        set_found = settings_file != 0;
        if (!set_found) return;
        if ($fscanf(settings_file, "%h %h %h %h %d %d", feed_ip, feed_port, stock_number,
                    window_base, start_point, start_delay) != 6) begin
            $fatal(1, "%s has malformed settings", directory);
        end
        $fclose(settings_file);
        cfg_rx.feed_ip = feed_ip;
        cfg_rx.feed_port = feed_port[15:0];
        cfg_rx.stock_number = stock_number[15:0];
        cfg_rx.window_base = window_base;
        cfg_rx.start_point = start_point[1:0];
        cfg_rx.start_delay = new_start_delay < 0 ? start_delay[1:0] : 2'(new_start_delay);
        cfg_rx.minimum_shares = 32'd100;
        cfg_rx.maximum_order_shares = 32'd100;
        cfg_rx.maximum_price_step = 32'd5000;
        cfg_rx.maximum_frames = '1;
        cfg_rx.maximum_total_shares = '1;
        cfg_tx.destination_mac = 48'h020000000001;
        cfg_tx.source_mac = 48'h020000000002;
        cfg_tx.source_ip = 32'hC0A80A01;
        cfg_tx.exchange_ip = EXCHANGE_IP;
        cfg_tx.discard_ip = DISCARD_IP;
        cfg_tx.source_port = 16'd5001;
        cfg_tx.destination_port = 16'd5002;

        words_file = $fopen({directory, "/words.bin"}, "rb");
        operations_file = $fopen({directory, "/operations.bin"}, "rb");
        orders_file = $fopen({directory, "/orders.bin"}, "rb");
        run_number = -1;
        {operations_checked, wrong_operations, operations_after_stale} = '0;
        {exchange_frames, discard_frames, wrong_orders} = '0;
        {orders_not_started, orders_not_committed, stale_runs} = '0;
        {unexplained_orders, cut_off_orders} = '0;
        rx_totals = '0;
        tx_totals = '0;
        words_since_pause = 0;
        frames_sent = 0;
        read_next_operation();
        read_next_order();

        while ($fread(word_bytes, words_file) == 10) begin
            for (int index = 0; index < 10; index++) word = {word[71:0], word_bytes[index]};
            if (word.reset_before) begin
                if (run_number >= 0) finish_run();
                start_run();
            end
            // The receiver leaves 1 cycle in 33 empty, even inside a frame
            if (words_since_pause == 32) begin
                send_idle_cycles(1);
                words_since_pause = 0;
            end
            @(negedge rx_clk);
            s_axis_tvalid = 1'b1;
            s_axis_tdata = word.tdata;
            s_axis_tkeep = word.tkeep;
            s_axis_tlast = word.is_last;
            s_axis_tuser = word.bad_frame;
            words_since_pause++;
            if (word.is_last) begin
                frames_sent++;
                send_idle_cycles(gap_between_frames);
                words_since_pause = 0;
            end
        end
        finish_run();
        $fclose(words_file);
        $fclose(operations_file);
        $fclose(orders_file);

        $display("  sent %0d frames in %0d runs: %0d orders, %0d discarded", frames_sent,
                 run_number + 1, exchange_frames, discard_frames);
        check_equal($sformatf("wrong best prices in %0d operations, %0d of them after stale",
                              operations_checked, operations_after_stale), wrong_operations, 0);
        check_equal($sformatf("wrong orders of %0d", exchange_frames + discard_frames),
                    wrong_orders, 0);
        check_equal($sformatf("orders missing for no reason, of %0d not started and %0d discarded",
                              orders_not_started, orders_not_committed), unexplained_orders, 0);
        check_equal("frames sent and cnt_go", rx_totals.go, exchange_frames + discard_frames);
        check_equal("exchange frames and cnt_exchange", tx_totals.exchange, exchange_frames);
        check_equal("exchange frames and late commits against cnt_commit", rx_totals.commit,
                    exchange_frames + tx_totals.late_commit);
        check_equal("cnt_busy", tx_totals.busy, 0);
    endtask

    task automatic check_no_faults();
        check_equal("stale runs", stale_runs, 0);
        check_equal("cnt_late_commit", tx_totals.late_commit, 0);
        $display("  info  cnt_skipped: %0d, cnt_unsettled: %0d", rx_totals.skipped,
                 rx_totals.unsettled);
    endtask

    task automatic run_required_set(input string set_name, input int gap_between_frames,
                                    input int new_start_delay = -1);
        logic set_found;
        run_set(set_name, gap_between_frames, set_found, new_start_delay);
        if (!set_found) $fatal(1, "%s is missing. Run make_test_vectors.py first", set_name);
    endtask

    initial begin
        logic hour_found;
        if ($test$plusargs("hour")) begin
            // Test 6, whole design: the first hour of SPY after the open, at line rate
            $display("Test 6: whole design, the first hour of SPY, frames at line rate");
            run_required_set("hour_shares", LINE_RATE_GAP);
            check_no_faults();
        end else begin
            // Test 1, whole design: a real minute of SPY with pauses between the frames
            $display("Test 1: whole design, one minute of SPY, start on shares");
            run_required_set("minute_shares", WIDE_GAP);
            check_no_faults();

            // Test 2, speculative send: the same minute, starting on the stock
            $display("Test 2: speculative send, one minute of SPY, start on the stock");
            run_required_set("minute_stock", WIDE_GAP);
            check_no_faults();

            // Test 3, speculative send: the same minute, waiting for the price
            $display("Test 3: speculative send, one minute of SPY, start on the price");
            run_required_set("minute_price", WIDE_GAP);
            check_no_faults();

            // Test 4, Ethernet: the same minute with frames as close as the link allows
            $display("Test 4: Ethernet, one minute of SPY, frames at line rate");
            run_required_set("minute_shares", LINE_RATE_GAP);
            check_no_faults();

            // Test 5, MoldUDP64 and Ethernet: lost, repeated, corrupted and cut-off packets
            $display("Test 5: MoldUDP64 and Ethernet, runs with one fault each");
            run_required_set("faults", WIDE_GAP);
            $display("  info  stale runs: %0d, frames of cut-off messages: %0d", stale_runs,
                     cut_off_orders);
            $display("  info  orders sent before their packet proved corrupted: %0d",
                     rx_totals.escaped);

            // Test 7, MoldUDP64 and Ethernet: the same faults with other packets right behind them
            $display("Test 7: MoldUDP64 and Ethernet, faults at line rate, X between the words");
            drive_unknowns = 1'b1;
            run_required_set("faults", LINE_RATE_GAP);
            drive_unknowns = 1'b0;

            // Test 8, speculative send: the longest delay of a start on the stock
            $display("Test 8: speculative send, start on the stock with the longest delay");
            run_required_set("minute_stock", WIDE_GAP, 3);
            check_no_faults();
        end

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
