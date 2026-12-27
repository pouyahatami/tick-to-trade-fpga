// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks each rule that starts, commits or blocks an order in trigger

`timescale 1ns / 1ps
`default_nettype none

module trigger_tb;

    import itch_pkg::*;

    // The RX clock of the 10 Gb/s MAC, 161.13 MHz
    localparam realtime CLOCK_PERIOD = 6.206ns;
    // A short second, so that the frame limit can be tested
    localparam int CYCLES_PER_SECOND = 2000;
    localparam logic [31:0] BID = 32'd3_224_000;
    localparam logic [1:0] ON_STOCK = 2'd0;
    localparam logic [1:0] ON_SHARES = 2'd1;
    localparam logic [1:0] ON_PRICE = 2'd2;

    logic            clk = 1'b0;
    logic            rst = 1'b1;
    logic            cfg_armed;
    logic            cfg_kill;
    logic [1:0]      cfg_start_point;
    logic [1:0]      cfg_start_delay;
    logic [31:0]     cfg_minimum_shares;
    logic [31:0]     cfg_order_shares;
    logic [31:0]     cfg_maximum_order_shares;
    logic [31:0]     cfg_maximum_price_step;
    logic [31:0]     cfg_maximum_frames;
    logic [31:0]     cfg_maximum_total_shares;
    logic            s_add_known;
    logic            s_shares_known;
    logic            s_operation_valid;
    operation_kind_t s_kind;
    logic            s_is_buy;
    logic [31:0]     s_shares;
    logic [31:0]     s_price;
    logic [31:0]     s_message_sequence;
    logic            s_halted;
    logic            s_wrong_length;
    logic            s_malformed;
    logic            s_packet_end;
    logic            s_packet_bad;
    logic            s_gap;
    logic            s_seq_error;
    logic            s_fifo_overflow;
    logic            s_bid_valid;
    logic [31:0]     s_bid_price;
    logic            s_ask_valid;
    logic [31:0]     s_ask_price;
    logic            s_book_ready;
    logic            s_settled;
    book_stale_t     s_book_stale;
    logic            m_go_toggle;
    logic            m_commit;
    logic [31:0]     m_order_price;
    logic [31:0]     m_order_number;
    logic [31:0]     m_order_sequence;
    logic            m_stale;
    feed_stale_t     m_feed_stale;
    logic [31:0]     cnt_go;
    logic [31:0]     cnt_commit;
    logic [31:0]     cnt_skipped;
    logic [31:0]     cnt_rate_blocked;
    logic [31:0]     cnt_unsettled;
    logic [31:0]     cnt_price_blocked;
    logic [31:0]     cnt_escaped;
    logic [31:0]     cnt_total_blocked;
    logic [31:0]     committed_shares;

    trigger #(.CYCLES_PER_SECOND(CYCLES_PER_SECOND)) dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    // What the outputs did since the last message started
    int   cycle_number = 0;
    int   gos_seen = 0;
    int   go_cycle = 0;
    int   commit_first_cycle = 0;
    int   commit_length = 0;
    logic previous_toggle = 1'b0;

    // A reset must clear the commit at its first edge, before the TX side could see it
    int   commits_in_reset = 0;
    logic previous_rst = 1'b0;

    always @(posedge clk) begin
        if (previous_rst && m_commit !== 1'b0) commits_in_reset++;
        previous_rst = rst;
    end

    // Counts the frames of each second, which starts at the first edge without reset
    int   cycle_of_second = 0;
    int   gos_this_second = 0;
    int   most_gos_in_a_second = 0;
    int   seconds_without_go = 0;

    always @(posedge clk) begin
        if (rst) begin
            cycle_of_second = 0;
            gos_this_second = 0;
            most_gos_in_a_second = 0;
            seconds_without_go = 0;
        end else begin
            if (dut.go === 1'b1) gos_this_second++;
            cycle_of_second++;
            if (cycle_of_second == CYCLES_PER_SECOND) begin
                if (gos_this_second > most_gos_in_a_second) most_gos_in_a_second = gos_this_second;
                if (gos_this_second == 0) seconds_without_go++;
                cycle_of_second = 0;
                gos_this_second = 0;
            end
        end
    end

    int total_checks = 0;
    int failed_checks = 0;

    always @(posedge clk) begin
        cycle_number++;
        if (m_go_toggle !== previous_toggle && !rst) begin
            gos_seen++;
            go_cycle = cycle_number;
        end
        if (m_commit === 1'b1) begin
            if (commit_length == 0) commit_first_cycle = cycle_number;
            commit_length++;
        end
        previous_toggle = m_go_toggle;
    end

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

    task automatic clear_events();
        {s_add_known, s_shares_known, s_operation_valid, s_wrong_length, s_malformed,
         s_packet_end, s_packet_bad, s_fifo_overflow} = '0;
    endtask

    task automatic wait_cycles(input int cycle_count);
        repeat (cycle_count) begin
            @(negedge clk);
            clear_events();
        end
    endtask

    // Everything allows an order after this, so each test changes only what it is about
    task automatic start_test();
        @(negedge clk);
        rst = 1'b1;
        clear_events();
        cfg_armed = 1'b1;
        cfg_kill = 1'b0;
        cfg_start_point = ON_SHARES;
        cfg_start_delay = 2'd0;
        cfg_minimum_shares = 32'd100;
        cfg_order_shares = 32'd100;
        cfg_maximum_order_shares = 32'd100;
        cfg_maximum_price_step = 32'd5000;
        cfg_maximum_frames = 32'd1000;
        cfg_maximum_total_shares = '1;
        {s_halted, s_gap, s_seq_error} = '0;
        s_bid_valid = 1'b1;
        s_bid_price = BID;
        s_ask_valid = 1'b1;
        s_ask_price = BID + 32'd100;
        s_book_ready = 1'b1;
        s_settled = 1'b1;
        s_book_stale = '0;
        wait_cycles(2);
        rst = 1'b0;
        wait_cycles(3);
        gos_seen = 0;
        commit_length = 0;
    endtask

    // Send one Add as itch_decode does: stock, 3 cycles later the shares, then the price
    task automatic send_add(input logic is_buy, input logic [31:0] shares,
                            input logic [31:0] price, input logic price_in_last_word,
                            input logic packet_is_bad, input int shares_to_price = 1);
        gos_seen = 0;
        commit_length = 0;
        @(negedge clk);
        clear_events();
        s_kind = ADD;
        s_message_sequence = $urandom;
        s_price = $urandom;
        s_shares = $urandom;
        s_is_buy = 1'($urandom);
        s_add_known = 1'b1;
        wait_cycles(3);
        s_shares_known = 1'b1;
        s_is_buy = is_buy;
        s_shares = shares;
        wait_cycles(shares_to_price);
        s_operation_valid = 1'b1;
        s_price = price;
        s_packet_end = price_in_last_word;
        s_packet_bad = price_in_last_word && packet_is_bad;
        wait_cycles(1);
        if (!price_in_last_word) begin
            wait_cycles(2);
            s_packet_end = 1'b1;
            s_packet_bad = packet_is_bad;
        end
        wait_cycles(20);
    endtask

    task automatic check_add(input string check_name, input int expected_gos,
                             input int expected_commits);
        check_equal({check_name, ", go"}, gos_seen, expected_gos);
        check_equal({check_name, ", commit"}, commit_length != 0, expected_commits);
    endtask

    // A buy of 100 shares one cent above the best bid
    task automatic send_good_add();
        send_add(1'b1, 32'd100, BID + 32'd100, 1'b1, 1'b0);
    endtask

    task automatic check_blocked(input string check_name);
        send_good_add();
        check_add(check_name, 0, 0);
    endtask

    typedef enum {
        DISARMED, KILLED, HALTED, BOOK_NOT_READY, GAP, SEQUENCE_ERROR,
        WRONG_LENGTH, MALFORMED, PACKET_BAD, FIFO_OVERFLOW, BOOK_STALE
    } blocker_t;

    // The first six last until the end of the test, and the others for one cycle
    task automatic apply_blocker(input blocker_t blocker);
        case (blocker)
            DISARMED:       cfg_armed = 1'b0;
            KILLED:         cfg_kill = 1'b1;
            HALTED:         s_halted = 1'b1;
            BOOK_NOT_READY: s_book_ready = 1'b0;
            GAP:            s_gap = 1'b1;
            SEQUENCE_ERROR: s_seq_error = 1'b1;
            WRONG_LENGTH:   s_wrong_length = 1'b1;
            MALFORMED:      s_malformed = 1'b1;
            PACKET_BAD:     {s_packet_end, s_packet_bad} = 2'b11;
            FIFO_OVERFLOW:  s_fifo_overflow = 1'b1;
            default:        s_book_stale = 6'b000001;
        endcase
    endtask

    // One good Add, whose fields are X in every cycle that does not use them. The frame starts in
    // cycle SHARES_CYCLE, and a blocker or a reset can come in any cycle
    localparam int SHARES_CYCLE = 5;
    localparam int NEVER = -1;

    task automatic send_add_by_cycle(input int price_cycle, input int blocker_cycle = NEVER,
                                     input blocker_t blocker = DISARMED,
                                     input int reset_cycle = NEVER);
        gos_seen = 0;
        commit_length = 0;
        for (int cycle = 0; cycle < price_cycle + 30; cycle++) begin
            @(negedge clk);
            clear_events();
            s_book_stale = '0;
            {s_kind, s_is_buy, s_shares, s_price, s_message_sequence} = 'x;
            s_add_known = cycle == SHARES_CYCLE - 3;
            s_shares_known = cycle == SHARES_CYCLE;
            s_operation_valid = cycle == price_cycle;
            if (s_add_known || s_shares_known || s_operation_valid) begin
                s_message_sequence = 32'd77;
            end
            if (s_shares_known || s_operation_valid) begin
                s_is_buy = 1'b1;
                s_shares = 32'd100;
            end
            if (s_operation_valid) begin
                s_kind = ADD;
                s_price = BID + 32'd100;
            end
            if (cycle == blocker_cycle) apply_blocker(blocker);
            rst = cycle == reset_cycle;
        end
        clear_events();
    endtask

    // A reset of one cycle. The other inputs keep their values
    task automatic pulse_reset();
        rst = 1'b1;
        wait_cycles(1);
        rst = 1'b0;
    endtask

    // The shares of a good Add, which start a frame. The caller decides when its price arrives
    task automatic start_frame_on_shares();
        s_kind = ADD;
        s_is_buy = 1'b1;
        s_shares = 32'd100;
        s_price = BID + 32'd100;
        s_shares_known = 1'b1;
        wait_cycles(1);
    endtask

    initial begin
        // Test 1, speculative send: when go and commit rise for each start point
        $display("Test 1: speculative send, order fields and start points");
        start_test();
        send_good_add();
        check_add("start on shares", 1, 1);
        check_equal("cycles from go to commit", commit_first_cycle - go_cycle, 1);
        check_equal("commit is gone 12 cycles after go", commit_first_cycle + commit_length
                                                         - go_cycle, 12);
        check_equal("price", m_order_price, BID + 32'd100);
        check_equal("order number", m_order_number, 1);
        check_equal("sequence number", m_order_sequence, s_message_sequence);
        send_add(1'b1, 32'd100, BID + 32'd200, 1'b1, 1'b0, 2);
        check_equal("cycles from go to commit, price 2 words later", commit_first_cycle - go_cycle,
                    2);
        cfg_start_point = ON_STOCK;
        for (int delay = 0; delay < 4; delay++) begin
            cfg_start_delay = 2'(delay);
            send_good_add();
            check_add($sformatf("start on stock, delay %0d", delay), 1, 1);
            check_equal("cycles from go to commit", commit_first_cycle - go_cycle, 4 - delay);
        end
        cfg_start_delay = 2'd0;
        cfg_start_point = ON_PRICE;
        send_good_add();
        check_add("start on price", 1, 1);
        check_equal("cycles from go to commit", commit_first_cycle - go_cycle, 0);

        // Test 2, trading rule: side, shares and price of the new order
        $display("Test 2: trading rule, side, shares and price");
        for (int start_point = 0; start_point < 3; start_point++) begin
            start_test();
            cfg_start_point = 2'(start_point);
            $display("  start point %0d", start_point);
            send_add(1'b0, 32'd100, BID + 32'd100, 1'b1, 1'b0);
            check_add("sell", start_point == 0, 0);
            send_add(1'b1, 32'd99, BID + 32'd100, 1'b1, 1'b0);
            check_add("99 shares", start_point == 0, 0);
            send_add(1'b1, 32'd100, BID, 1'b1, 1'b0);
            check_add("price at the best bid", start_point != 2, 0);
            send_add(1'b1, 32'd100, BID - 32'd100, 1'b1, 1'b0);
            check_add("price below the best bid", start_point != 2, 0);
            check_equal("cnt_price_blocked", cnt_price_blocked, 0);
            send_add(1'b1, 32'd100, BID + 32'd5000, 1'b1, 1'b0);
            check_add("price 50 cents above", 1, 1);
            send_add(1'b1, 32'd100, BID + 32'd5001, 1'b1, 1'b0);
            check_add("price more than 50 cents above", start_point != 2, 0);
            check_equal("cnt_price_blocked", cnt_price_blocked, 1);
            s_bid_valid = 1'b0;
            send_good_add();
            check_add("no best bid", start_point != 2, 0);
        end

        // Test 3, safety: each condition that must stop the frame itself
        $display("Test 3: safety, conditions that stop the frame");
        start_test();
        cfg_armed = 1'b0;
        check_blocked("not armed");
        cfg_armed = 1'b1;
        cfg_kill = 1'b1;
        check_blocked("kill switch");
        cfg_kill = 1'b0;
        s_halted = 1'b1;
        check_blocked("halted");
        s_halted = 1'b0;
        s_book_ready = 1'b0;
        check_blocked("book not ready");
        s_book_ready = 1'b1;
        send_good_add();
        check_add("everything allows it again", 1, 1);

        // Test 4, safety: conditions that stop the commit but not the frame
        $display("Test 4: safety, conditions that stop only the commit");
        start_test();
        s_settled = 1'b0;
        send_good_add();
        check_add("book not settled", 1, 0);
        check_equal("cnt_unsettled", cnt_unsettled, 1);
        s_settled = 1'b1;
        // The best bid of the cycle before is not final yet when settled has only just risen
        for (int settled_now = 0; settled_now < 2; settled_now++) begin
            fork
                send_good_add();
                begin
                    @(posedge s_shares_known);
                    s_settled = !settled_now;
                    @(negedge clk);
                    s_settled = 1'(settled_now);
                    @(negedge clk);
                    s_settled = 1'b1;
                end
            join
            check_add($sformatf("settled only %s the price", settled_now ? "with" : "before"),
                      1, 0);
        end
        cfg_order_shares = 32'd101;
        send_good_add();
        check_add("order larger than the share limit", 1, 0);
        cfg_order_shares = 32'd100;
        send_good_add();
        check_add("everything allows it again", 1, 1);

        // Test 5, safety: everything that makes the book stale, which lasts until reset
        $display("Test 5: safety, everything that makes the book stale");
        for (int cause = 0; cause < 8; cause++) begin
            feed_stale_t expected_reasons;
            expected_reasons = '0;
            start_test();
            @(negedge clk);
            clear_events();
            case (cause)
                0: {s_wrong_length, expected_reasons.wrong_length} = '1;
                1: {s_malformed, expected_reasons.malformed_packet} = '1;
                2: {s_packet_end, s_packet_bad, expected_reasons.bad_packet} = '1;
                3: {s_packet_end, s_gap, expected_reasons.sequence_gap} = '1;
                4: {s_packet_end, s_seq_error, expected_reasons.sequence_error} = '1;
                5: {s_fifo_overflow, expected_reasons.queue_overflow} = '1;
                6: s_book_stale = 6'b000001;
                // A gap in a corrupted packet is blamed on the corruption alone
                default: {s_packet_end, s_packet_bad, s_gap, expected_reasons.bad_packet} = '1;
            endcase
            wait_cycles(1);
            {s_gap, s_seq_error} = '0;
            s_book_stale = '0;
            check_blocked($sformatf("cause %0d", cause));
            check_equal("stale", m_stale, 1);
            check_equal("reasons", m_feed_stale, expected_reasons);
        end

        // Test 6, MoldUDP64: a gap or sequence error blocks its own packet at once
        $display("Test 6: MoldUDP64, a gap or sequence error blocks its own packet");
        start_test();
        s_gap = 1'b1;
        check_blocked("gap");
        start_test();
        s_seq_error = 1'b1;
        check_blocked("sequence error");

        // Test 7, Ethernet: a corrupted packet, seen with the price or after it
        $display("Test 7: Ethernet, corrupted packets");
        start_test();
        send_add(1'b1, 32'd100, BID + 32'd100, 1'b1, 1'b1);
        check_add("price in the last word", 1, 0);
        check_equal("cnt_escaped", cnt_escaped, 0);
        start_test();
        send_add(1'b1, 32'd100, BID + 32'd100, 1'b0, 1'b1);
        check_add("price before the last word", 1, 1);
        check_equal("cnt_escaped", cnt_escaped, 1);
        check_blocked("next message");

        // Test 8, speculative send: two adds closer than 16 cycles start only one frame
        $display("Test 8: speculative send, spacing between frames");
        for (int spacing = 14; spacing <= 17; spacing++) begin
            start_test();
            s_kind = ADD;
            s_is_buy = 1'b1;
            s_shares = 32'd100;
            s_price = BID + 32'd100;
            repeat (2) begin
                @(negedge clk);
                clear_events();
                s_shares_known = 1'b1;
                wait_cycles(1);
                s_operation_valid = 1'b1;
                wait_cycles(spacing - 2);
            end
            wait_cycles(20);
            check_equal($sformatf("frames at %0d cycles", spacing), gos_seen, spacing < 16 ? 1 : 2);
            check_equal("cnt_skipped", cnt_skipped, spacing < 16);
            check_equal("cnt_commit", cnt_commit, spacing < 16 ? 1 : 2);
        end

        // Test 9, safety: discarded frames count toward the limit, which starts again each second
        $display("Test 9: safety, frames per second");
        start_test();
        cfg_maximum_frames = 32'd3;
        repeat (5) send_add(1'b1, 32'd100, BID, 1'b1, 1'b0);
        check_equal("cnt_go", cnt_go, 3);
        check_equal("cnt_rate_blocked", cnt_rate_blocked, 2);
        wait_cycles(CYCLES_PER_SECOND);
        send_good_add();
        check_add("next second", 1, 1);

        // Test 10, speculative send: a price that never arrives leaves no commit behind
        $display("Test 10: speculative send, a message cut off before its price");
        start_test();
        gos_seen = 0;
        commit_length = 0;
        @(negedge clk);
        s_kind = ADD;
        s_is_buy = 1'b1;
        s_shares = 32'd100;
        s_price = BID + 32'd100;
        s_shares_known = 1'b1;
        wait_cycles(1);
        s_packet_end = 1'b1;
        wait_cycles(1);
        // Without a go of its own, this price must not commit the frame that is still leaving
        s_operation_valid = 1'b1;
        wait_cycles(20);
        check_add("cut off", 1, 0);

        // Test 11, ITCH: only an Add can commit
        $display("Test 11: ITCH, a Replace does not commit");
        start_test();
        gos_seen = 0;
        commit_length = 0;
        @(negedge clk);
        s_is_buy = 1'b1;
        s_shares = 32'd100;
        s_price = BID + 32'd100;
        s_kind = REPLACE;
        s_operation_valid = 1'b1;
        cfg_start_point = ON_PRICE;
        wait_cycles(20);
        check_add("replace", 0, 0);

        // Test 12, speculative send: only a start on the stock can be delayed. A later start on the
        // shares or the price would come after the price, and could take the price of the next Add
        $display("Test 12: speculative send, a start on shares or price ignores the delay");
        for (int start_point = 1; start_point < 3; start_point++) begin
            for (int delay = 0; delay < 4; delay++) begin
                start_test();
                cfg_start_point = 2'(start_point);
                cfg_start_delay = 2'(delay);
                send_good_add();
                check_add($sformatf("start point %0d, delay %0d", start_point, delay), 1, 1);
                check_equal("cycles from go to commit", commit_first_cycle - go_cycle,
                            start_point == 1 ? 1 : 0);
                check_equal("sequence number", m_order_sequence, s_message_sequence);
            end
        end

        // Test 13, safety: all orders since the reset together stay within the share limit
        $display("Test 13: safety, total shares of all orders");
        for (int start_point = 0; start_point < 3; start_point++) begin
            $display("  start point %0d", start_point);
            start_test();
            cfg_start_point = 2'(start_point);
            cfg_maximum_total_shares = 32'd299;
            send_add(1'b1, 32'd100, BID, 1'b1, 1'b0);
            check_equal("shares after a discarded frame", committed_shares, 0);
            repeat (2) begin
                send_good_add();
                check_add("within the limit", 1, 1);
            end
            check_equal("cnt_total_blocked before the limit", cnt_total_blocked, 0);
            check_blocked("299 shares allowed, 300 needed");
            check_equal("committed shares", committed_shares, 200);
            check_equal("cnt_total_blocked", cnt_total_blocked, 1);
            cfg_maximum_total_shares = 32'd300;
            send_good_add();
            check_add("300 shares allowed, 300 needed", 1, 1);
            check_blocked("limit reached");
        end
        start_test();
        cfg_maximum_total_shares = 32'd100;
        send_good_add();
        check_add("a reset starts the total again", 1, 1);
        start_test();
        cfg_maximum_total_shares = 32'd0;
        check_blocked("limit of 0");
        // The sum must not wrap around to a small number
        start_test();
        cfg_order_shares = 32'hFFFFFFFF;
        cfg_maximum_order_shares = 32'hFFFFFFFF;
        send_good_add();
        check_add("largest order and largest limit", 1, 1);
        check_blocked("second largest order");

        // Test 14, safety: the total counts an order before the closest possible next frame
        $display("Test 14: safety, total shares with frames as close as allowed");
        start_test();
        cfg_maximum_total_shares = 32'd100;
        gos_seen = 0;
        s_kind = ADD;
        s_is_buy = 1'b1;
        s_shares = 32'd100;
        s_price = BID + 32'd100;
        repeat (2) begin
            @(negedge clk);
            clear_events();
            s_shares_known = 1'b1;
            // The latest price that can still commit its frame
            wait_cycles(11);
            s_operation_valid = 1'b1;
            wait_cycles(4);
        end
        wait_cycles(20);
        check_equal("frames", gos_seen, 1);
        check_equal("cnt_commit", cnt_commit, 1);
        check_equal("cnt_total_blocked", cnt_total_blocked, 1);

        // Test 15, order book: a best bid at or above the best ask means that the book is wrong
        $display("Test 15: order book, crossed prices");
        for (int ask_offset = -1; ask_offset < 2; ask_offset++) begin
            start_test();
            s_ask_price = BID + 32'(ask_offset * 100);
            wait_cycles(2);
            s_ask_price = BID + 32'd100;
            send_good_add();
            check_add($sformatf("ask was %0d cents from the bid", ask_offset), ask_offset > 0,
                      ask_offset > 0);
            check_equal("stale", m_stale, ask_offset <= 0);
            check_equal("crossed_book", m_feed_stale.crossed_book, ask_offset <= 0);
        end
        for (int missing_side = 0; missing_side < 2; missing_side++) begin
            start_test();
            s_ask_price = BID - 32'd100;
            // The reset ended with the prices of start_test, so the book is not stale yet
            s_bid_valid = missing_side != 0;
            s_ask_valid = missing_side == 0;
            wait_cycles(3);
            check_equal(missing_side ? "stale without an ask" : "stale without a bid", m_stale, 0);
        end
        start_test();
        s_halted = 1'b1;
        wait_cycles(1);
        s_ask_price = BID;
        wait_cycles(3);
        check_equal("stale while halted", m_stale, 0);
        s_halted = 1'b0;
        wait_cycles(3);
        check_equal("stale when trading starts with crossed prices", m_stale, 1);
        // The prices are final one cycle before the first commit that may use them
        start_test();
        fork
            send_good_add();
            begin
                @(posedge s_shares_known);
                s_ask_price = BID;
            end
        join
        check_add("crossed one cycle before the price", 1, 0);
        // Prices that cross for one cycle must block every later cycle, with no gap
        for (int cycles_after = 1; cycles_after < 6; cycles_after++) begin
            start_test();
            gos_seen = 0;
            s_ask_price = BID;
            wait_cycles(1);
            s_ask_price = BID + 32'd100;
            wait_cycles(cycles_after - 1);
            s_kind = ADD;
            s_is_buy = 1'b1;
            s_shares = 32'd100;
            s_shares_known = 1'b1;
            wait_cycles(4);
            check_equal($sformatf("go %0d cycles after the prices crossed", cycles_after),
                        gos_seen, 0);
        end

        // Test 16, safety: everything that must stop an order, in every cycle around go and commit
        $display("Test 16: safety, each blocker in every cycle around go and commit");
        for (int blocker = 0; blocker <= BOOK_STALE; blocker++) begin
            for (int blocker_cycle = 3; blocker_cycle <= 9; blocker_cycle++) begin
                start_test();
                send_add_by_cycle(7, blocker_cycle, blocker_t'(blocker));
                // It works in its own cycle, so only a later one lets the go or the commit pass
                check_add($sformatf("blocker %0d in cycle %0d", blocker, blocker_cycle),
                          blocker_cycle > SHARES_CYCLE, blocker_cycle > 7);
            end
        end

        // Test 17, register control: a 1-cycle reset in every cycle of an order
        $display("Test 17: register control, reset in every cycle around go and commit");
        for (int reset_cycle = 3; reset_cycle <= 20; reset_cycle++) begin
            logic order_is_sent;
            // The share total is checked again 1 cycle after a reset, and until then nothing starts
            order_is_sent = reset_cycle < SHARES_CYCLE - 1;
            start_test();
            send_add_by_cycle(7, NEVER, DISARMED, reset_cycle);
            check_equal($sformatf("reset in cycle %0d, commit after it", reset_cycle), m_commit, 0);
            // An order that starts after the reset is complete. Any other must leave no trace
            check_equal("cnt_go", cnt_go, order_is_sent);
            check_equal("cnt_commit", cnt_commit, order_is_sent);
            check_equal("order number", m_order_number, order_is_sent);
            send_good_add();
            check_add("next order", 1, 1);
        end

        check_equal("cycles with commit after a reset edge, all tests", commits_in_reset, 0);

        // Test 18, trading rule: the smallest and largest values of each field and limit
        $display("Test 18: trading rule, smallest and largest prices, shares and limits");
        start_test();
        s_bid_price = 32'hFFFFFF00;
        s_ask_valid = 1'b0;
        wait_cycles(2);
        send_add(1'b1, 32'd100, 32'hFFFFFFFF, 1'b1, 1'b0);
        check_add("highest price, limit past 32 bits", 1, 1);
        start_test();
        s_bid_price = 32'd0;
        wait_cycles(2);
        send_add(1'b1, 32'd100, 32'd0, 1'b1, 1'b0);
        check_add("price 0 at a best bid of 0", 1, 0);
        send_add(1'b1, 32'd100, 32'd1, 1'b1, 1'b0);
        check_add("price 1 at a best bid of 0", 1, 1);
        start_test();
        cfg_maximum_price_step = 32'd0;
        wait_cycles(2);
        send_add(1'b1, 32'd100, BID + 32'd1, 1'b1, 1'b0);
        check_add("price step of 0", 1, 0);
        check_equal("cnt_price_blocked", cnt_price_blocked, 1);
        start_test();
        cfg_maximum_price_step = 32'hFFFFFFFF;
        wait_cycles(2);
        send_add(1'b1, 32'd100, 32'hFFFFFFFF, 1'b1, 1'b0);
        check_add("largest price step", 1, 1);
        start_test();
        cfg_minimum_shares = 32'hFFFFFFFF;
        send_add(1'b1, 32'hFFFFFFFE, BID + 32'd100, 1'b1, 1'b0);
        check_add("1 share below the largest minimum", 0, 0);
        send_add(1'b1, 32'hFFFFFFFF, BID + 32'd100, 1'b1, 1'b0);
        check_add("largest number of shares", 1, 1);
        start_test();
        cfg_maximum_frames = 32'd0;
        check_blocked("frame limit of 0");
        check_equal("cnt_rate_blocked", cnt_rate_blocked, 1);

        // Test 19, safety: Adds all the time, so the limit is reached around the end of a second
        $display("Test 19: safety, frames per second at the end of each second");
        for (int frame_limit = 1; frame_limit <= 125; frame_limit += 31) begin
            start_test();
            cfg_maximum_frames = 32'(frame_limit);
            s_kind = ADD;
            s_is_buy = 1'b1;
            s_shares = 32'd100;
            s_price = BID;
            repeat (8 * CYCLES_PER_SECOND) begin
                @(negedge clk);
                clear_events();
                s_shares_known = 1'b1;
            end
            check_equal($sformatf("limit %0d, most frames in a second", frame_limit),
                        most_gos_in_a_second, frame_limit);
            check_equal("seconds without a frame", seconds_without_go, 0);
        end

        // Test 20, speculative send: the last cycle in which a price can still commit its frame
        $display("Test 20: speculative send, a price 1 to 15 cycles after go");
        for (int cycles_after_go = 1; cycles_after_go <= 15; cycles_after_go++) begin
            start_test();
            send_add_by_cycle(SHARES_CYCLE + cycles_after_go);
            check_add($sformatf("price %0d cycles after go", cycles_after_go), 1,
                      cycles_after_go < 12);
            check_equal("cycles with commit", commit_length,
                        cycles_after_go < 12 ? 12 - cycles_after_go : 0);
            check_equal("cnt_commit", cnt_commit, cycles_after_go < 12);
        end

        // Test 21, safety: a frame at the end of a second belongs to exactly one second
        $display("Test 21: safety, frame limit of 1 around the start of a second");
        for (int first_edge = CYCLES_PER_SECOND - 18; first_edge <= CYCLES_PER_SECOND + 1;
             first_edge++) begin
            start_test();
            cfg_maximum_frames = 32'd1;
            s_is_buy = 1'b1;
            s_shares = 32'd100;
            wait_cycles(first_edge - 1 - cycle_of_second);
            s_shares_known = 1'b1;
            wait_cycles(16);
            s_shares_known = 1'b1;
            wait_cycles(5);
            // The last cycle of a second counts toward the new one but still obeys the old limit,
            // so a frame there is blocked if the old second is full, and never sent in addition
            check_equal($sformatf("frames, the first at cycle %0d", first_edge), cnt_go,
                        first_edge < CYCLES_PER_SECOND
                        && first_edge + 16 > CYCLES_PER_SECOND ? 2 : 1);
        end

        // Test 22, register control: nothing from before a reset is left after it
        $display("Test 22: register control, nothing from before a reset is left after it");
        for (int delay = 1; delay < 4; delay++) begin
            start_test();
            cfg_start_point = ON_STOCK;
            cfg_start_delay = 2'(delay);
            s_add_known = 1'b1;
            wait_cycles(1);
            pulse_reset();
            wait_cycles(10);
            check_equal($sformatf("frames, reset during a start delay of %0d", delay), cnt_go, 0);
        end
        start_test();
        send_good_add();
        check_equal("go toggle before the reset", m_go_toggle, 1);
        pulse_reset();
        check_equal("go toggle after the reset", m_go_toggle, 0);
        start_test();
        start_frame_on_shares();
        check_equal("frames before the reset", cnt_go, 1);
        pulse_reset();
        wait_cycles(1);
        start_frame_on_shares();
        check_equal("frames right after the reset", cnt_go, 1);
        // The packet goes on after the reset, and its end reports that it was corrupted
        start_test();
        start_frame_on_shares();
        s_operation_valid = 1'b1;
        wait_cycles(1);
        check_equal("cnt_commit before the reset", cnt_commit, 1);
        pulse_reset();
        wait_cycles(1);
        {s_packet_end, s_packet_bad} = 2'b11;
        wait_cycles(2);
        check_equal("cnt_escaped, commit from before the reset", cnt_escaped, 0);
        start_test();
        s_ask_price = BID;
        pulse_reset();
        s_ask_price = BID + 32'd100;
        wait_cycles(3);
        check_equal("stale, prices crossed only during the reset", m_stale, 0);

        // Test 23, MoldUDP64: a lost packet blocks orders from the cycle after its verdict
        $display("Test 23: MoldUDP64, go right after a gap or sequence error of 1 cycle");
        for (int is_sequence_error = 0; is_sequence_error < 2; is_sequence_error++) begin
            for (int cycles_after = 1; cycles_after < 4; cycles_after++) begin
                start_test();
                s_packet_end = 1'b1;
                s_gap = !is_sequence_error;
                s_seq_error = 1'(is_sequence_error);
                wait_cycles(1);
                {s_gap, s_seq_error} = '0;
                wait_cycles(cycles_after - 1);
                start_frame_on_shares();
                wait_cycles(3);
                check_equal($sformatf("frames %0d cycles after a %s", cycles_after,
                                      is_sequence_error ? "sequence error" : "gap"), cnt_go, 0);
            end
        end

        // Test 24, speculative send: a later price stays out of the order that is leaving
        $display("Test 24: speculative send, a second price while the order is leaving");
        for (int cycles_after = 1; cycles_after < 12; cycles_after++) begin
            start_test();
            start_frame_on_shares();
            s_operation_valid = 1'b1;
            wait_cycles(cycles_after);
            s_price = BID + 32'd200;
            s_operation_valid = 1'b1;
            wait_cycles(1);
            check_equal($sformatf("order price, second price %0d cycles later", cycles_after),
                        m_order_price, BID + 32'd100);
            check_equal("cnt_commit", cnt_commit, 1);
        end

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
