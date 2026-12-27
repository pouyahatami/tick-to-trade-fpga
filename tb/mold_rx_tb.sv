// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks mold_rx against the packet sets written by make_test_vectors.py

`timescale 1ns / 1ps
`default_nettype none

module mold_rx_tb;

    // The RX clock of the 10 Gb/s MAC, 161.13 MHz
    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam int NO_RESET = -1;
    localparam int LARGEST_SET_PRINTED_IN_FULL = 100;
    localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;

    typedef enum {
        NO_GAPS,
        GAP_BEFORE_EVERY_WORD,
        ONE_IDLE_IN_33,
        RANDOM_GAPS,
        LONG_PAUSES
    } gap_mode_t;

    typedef struct packed {
        logic        forward;
        logic [63:0] sequence_number;
        logic [15:0] message_count;
        logic        gap;
        logic        is_repeat;
        logic        seq_error;
        logic        end_of_session;
    } verdict_t;

    typedef struct packed {
        logic [31:0] gap;
        logic [31:0] lost_messages;
        logic [31:0] is_repeat;
        logic [31:0] seq_error;
        logic [31:0] corrupted;
    } counters_t;

    typedef struct {
        string     description;
        int        first_word;
        int        word_count;
        logic      reset_before;
        logic      bad_frame;
        logic      match;
        logic      has_vlan_tag;
        int        match_word;
        int        verdict_word;
        verdict_t  verdict;
        counters_t counters_after;
    } packet_t;

    logic        clk = 1'b0;
    logic        rst = 1'b1;
    logic [63:0] s_axis_tdata = '0;
    logic [7:0]  s_axis_tkeep = '0;
    logic        s_axis_tvalid = 1'b0;
    logic        s_axis_tlast = 1'b0;
    logic        s_axis_tuser = 1'b0;
    logic        s_match_valid = 1'b0;
    logic        s_match = 1'b0;
    logic        s_has_vlan_tag = 1'b0;
    logic        m_count_arrives;
    logic        m_verdict_valid;
    logic        m_forward;
    logic [63:0] m_sequence;
    logic [15:0] m_message_count;
    logic        m_gap;
    logic        m_repeat;
    logic        m_seq_error;
    logic        m_end_of_session;
    logic [31:0] cnt_gap;
    logic [31:0] cnt_lost_messages;
    logic [31:0] cnt_repeat;
    logic [31:0] cnt_seq_error;
    logic [31:0] cnt_corrupted;

    mold_rx dut (.*);

    always #(CLOCK_PERIOD / 2) clk = ~clk;

    // The packet set of the current test
    packet_t     packets[$];
    logic [63:0] tdata_words[$];
    logic [7:0]  tkeep_words[$];

    // Which word the driver is sending, so the monitor needs nothing from the design to follow
    int driven_packet_index = 0;
    int driven_word_index = 0;
    int words_since_idle = 0;

    // Drives X on everything the design must not look at
    logic drive_unknowns = 1'b0;
    // The MAC gives tuser a meaning on the last word only
    logic random_early_tuser = 1'b0;

    int packets_sent = 0;

    // What the design was given on the previous rising edge, and the count it found in that word
    logic        reset_seen = 1'b0;
    logic        previous_rst;
    logic        previous_count_arrives;
    logic        previous_tvalid;
    int          previous_packet_index;
    int          previous_word_index;

    // The counters must include a packet one cycle after its last word leaves the design
    counters_t   expected_counters = '0;

    int   wrong_words_in_packet = 0;
    int   cycles_compared = 0;
    int   wrong_counts = 0;
    int   counter_mismatches = 0;
    int   flags_after_reset = 0;
    int   packets_checked = 0;
    int   wrong_packets = 0;

    int total_checks = 0;
    int failed_checks = 0;

    // The count must arrive once, in the word of the verdict
    logic [15:0] observed_message_count = '0;

    verdict_t  actual_verdict;
    counters_t actual_counters;

    // The number means nothing for a packet that ended before its count
    always_comb begin
        actual_verdict = {m_forward, m_sequence, observed_message_count, m_gap,
                          m_repeat, m_seq_error, m_end_of_session};
        if (m_verdict_valid && m_seq_error
            && packets[previous_packet_index].verdict.sequence_number == 64'd0) begin
            actual_verdict.sequence_number = 64'd0;
            actual_verdict.message_count = 16'd0;
        end
        actual_counters = {cnt_gap, cnt_lost_messages, cnt_repeat, cnt_seq_error, cnt_corrupted};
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

    // Large sets print only their first failures, and finish_test prints their total
    task automatic check_packet(input packet_t packet);
        string actual_text;
        actual_text = $sformatf("valid=%b %p", m_verdict_valid, actual_verdict);
        total_checks++;
        packets_checked++;
        if (wrong_words_in_packet == 0) begin
            if (packets.size() <= LARGEST_SET_PRINTED_IN_FULL) begin
                $display("  pass  %s: %s", packet.description, actual_text);
            end
        end else begin
            failed_checks++;
            wrong_packets++;
            if (packets.size() <= LARGEST_SET_PRINTED_IN_FULL
                || wrong_packets <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display("  FAIL  %s: %0d wrong words, last word has %s, expected valid=%b %p",
                         packet.description, wrong_words_in_packet, actual_text, packet.match,
                         packet.verdict);
            end
        end
    endtask

    // A packet that ends before its count has no count, which its number of 0 marks
    task automatic observe_count(input packet_t packet, input int word_index);
        logic count_expected;
        count_expected = word_index == packet.verdict_word
                         && !(packet.verdict.seq_error && packet.verdict.sequence_number == 64'd0);
        if (packet.match && previous_count_arrives !== count_expected) wrong_counts++;
    endtask

    task automatic compare_verdict(input packet_t packet, input int word_index);
        if (word_index == 0) wrong_words_in_packet = 0;
        if (packet.match && word_index >= packet.verdict_word) begin
            if (m_verdict_valid !== 1'b1 || actual_verdict !== packet.verdict) begin
                wrong_words_in_packet++;
            end
        end else if ({m_verdict_valid, m_forward, m_gap, m_repeat, m_seq_error, m_end_of_session}
                     !== 6'd0) begin
            wrong_words_in_packet++;
        end
        if (word_index == packet.word_count - 1) check_packet(packet);
    endtask

    always @(posedge clk) begin
        if (reset_seen) begin
            cycles_compared++;
            if (previous_rst) expected_counters = '0;
            if (actual_counters !== expected_counters) counter_mismatches++;
            // The next packet clears the flags too, so look before its first word can do that
            if (previous_rst && {m_verdict_valid, m_forward, m_gap, m_repeat, m_seq_error,
                                 m_end_of_session} !== 6'd0) begin
                flags_after_reset++;
            end
            if (previous_tvalid && !previous_rst) begin
                observe_count(packets[previous_packet_index], previous_word_index);
                compare_verdict(packets[previous_packet_index], previous_word_index);
                if (previous_word_index == packets[previous_packet_index].word_count - 1) begin
                    expected_counters = packets[previous_packet_index].counters_after;
                end
            end
        end
        reset_seen = reset_seen | rst;
        previous_rst = rst;
        previous_count_arrives = m_count_arrives;
        if (s_axis_tvalid && m_count_arrives) observed_message_count = m_message_count;
        previous_tvalid = s_axis_tvalid;
        previous_packet_index = driven_packet_index;
        previous_word_index = driven_word_index;
    end

    // Everything but tvalid is random, because the design must ignore it
    task automatic send_idle_cycles(input int cycle_count);
        repeat (cycle_count) begin
            @(negedge clk);
            s_axis_tvalid = 1'b0;
            s_axis_tdata = {$urandom, $urandom};
            s_axis_tkeep = 8'($urandom);
            {s_axis_tlast, s_axis_tuser} = 2'($urandom);
            {s_match_valid, s_match, s_has_vlan_tag} = 3'($urandom);
            if (drive_unknowns) begin
                {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser} = 'x;
                {s_match_valid, s_match, s_has_vlan_tag} = 'x;
            end
            words_since_idle = 0;
        end
    endtask

    task automatic apply_reset();
        send_idle_cycles(1);
        rst = 1'b1;
        send_idle_cycles(2);
        rst = 1'b0;
    endtask

    task automatic send_gap(input gap_mode_t gap_mode);
        case (gap_mode)
            GAP_BEFORE_EVERY_WORD: send_idle_cycles(1);
            ONE_IDLE_IN_33: if (words_since_idle == 32) send_idle_cycles(1);
            RANDOM_GAPS: if ($urandom_range(2) == 0) send_idle_cycles($urandom_range(3, 1));
            LONG_PAUSES: send_idle_cycles(100);
            default: ;
        endcase
    endtask

    // A reset on one of the words lasts 1 cycle, so the next word already counts again
    task automatic send_words(input int packet_index, input int word_count,
                              input gap_mode_t gap_mode, input int reset_word_index = NO_RESET);
        packet_t packet;
        packet = packets[packet_index];
        for (int word_index = 0; word_index < word_count; word_index++) begin
            send_gap(gap_mode);
            @(negedge clk);
            s_axis_tvalid = 1'b1;
            s_axis_tdata = tdata_words[packet.first_word + word_index];
            s_axis_tkeep = tkeep_words[packet.first_word + word_index];
            s_axis_tlast = word_index == packet.word_count - 1;
            s_axis_tuser = s_axis_tlast ? packet.bad_frame
                                        : random_early_tuser && 1'($urandom);
            rst = word_index == reset_word_index;
            for (int column = 0; column < 8; column++) begin
                if (drive_unknowns && !s_axis_tkeep[column]) s_axis_tdata[8 * column +: 8] = 'x;
            end
            // These follow the timing of pkt_filter
            s_match_valid = word_index >= packet.match_word;
            s_match = s_match_valid && packet.match;
            s_has_vlan_tag = packet.has_vlan_tag && word_index >= 2;
            driven_packet_index = packet_index;
            driven_word_index = word_index;
            words_since_idle++;
        end
    endtask

    task automatic send_all_packets(input gap_mode_t gap_mode);
        foreach (packets[packet_index]) begin
            if (packets[packet_index].reset_before) apply_reset();
            send_words(packet_index, packets[packet_index].word_count, gap_mode);
            packets_sent++;
        end
    endtask

    function automatic string read_line(input int file_handle, input string file_path);
        string line;
        if ($fgets(line, file_handle) == 0) $fatal(1, "%s ends too early", file_path);
        return line.substr(0, line.len() - 2);
    endfunction

    task automatic load_packet_set(input string file_name, output logic file_found);
        string       directory;
        string       file_path;
        int          file_handle;
        int          packet_count;
        packet_t     packet;
        logic        forward, gap, is_repeat, seq_error, end_of_session;
        logic [63:0] sequence_number;
        logic [15:0] message_count;
        logic [31:0] gaps, lost_messages, repeats, seq_errors, corrupted;
        logic [63:0] tdata;
        logic [7:0]  tkeep;
        if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/mold_rx";
        file_path = {directory, "/", file_name};
        file_handle = $fopen(file_path, "r");
        file_found = file_handle != 0;
        if (!file_found) return;

        packets.delete();
        tdata_words.delete();
        tkeep_words.delete();
        if ($sscanf(read_line(file_handle, file_path), "%d", packet_count) != 1) begin
            $fatal(1, "%s has a malformed header", file_path);
        end
        repeat (packet_count) begin
            packet.description = read_line(file_handle, file_path);
            packet.first_word = tdata_words.size();
            if ($sscanf(read_line(file_handle, file_path), "%d %b %b %b %b %d",
                        packet.word_count, packet.reset_before, packet.bad_frame, packet.match,
                        packet.has_vlan_tag, packet.match_word) != 6
                || $sscanf(read_line(file_handle, file_path), "%d %b %h %d %b %b %b %b",
                           packet.verdict_word, forward, sequence_number, message_count, gap,
                           is_repeat, seq_error, end_of_session) != 8
                || $sscanf(read_line(file_handle, file_path), "%d %h %d %d %d",
                           gaps, lost_messages, repeats, seq_errors, corrupted) != 5) begin
                $fatal(1, "%s has a malformed packet: %s", file_path, packet.description);
            end
            packet.verdict = {forward, sequence_number, message_count, gap, is_repeat, seq_error,
                              end_of_session};
            packet.counters_after = {gaps, lost_messages, repeats, seq_errors, corrupted};
            repeat (packet.word_count) begin
                if ($sscanf(read_line(file_handle, file_path), "%h %h", tdata, tkeep) != 2) begin
                    $fatal(1, "%s has a malformed word: %s", file_path, packet.description);
                end
                tdata_words.push_back(tdata);
                tkeep_words.push_back(tkeep);
            end
            packets.push_back(packet);
        end
        $fclose(file_handle);
    endtask

    task automatic begin_loaded_test();
        apply_reset();
        cycles_compared = 0;
        wrong_counts = 0;
        counter_mismatches = 0;
        flags_after_reset = 0;
        packets_sent = 0;
        packets_checked = 0;
        wrong_packets = 0;
    endtask

    task automatic start_test(input string file_name);
        logic file_found;
        load_packet_set(file_name, file_found);
        if (!file_found) $fatal(1, "%s is missing. Run make_test_vectors.py first", file_name);
        begin_loaded_test();
    endtask

    task automatic finish_test();
        send_idle_cycles(4);
        @(posedge clk);
        check_equal("packets checked", packets_checked, packets_sent);
        check_equal($sformatf("wrong packets of %0d", packets_checked), wrong_packets, 0);
        check_equal("words where the count arrives wrongly or not at all", wrong_counts, 0);
        check_equal($sformatf("cycles of %0d where a counter is wrong", cycles_compared),
                    counter_mismatches, 0);
        check_equal("cycles in reset where a flag is still set", flags_after_reset, 0);
    endtask

    initial begin
        logic capture_found;

        // Test 1, MoldUDP64: each case in the project spec's table, sent back to back
        $display("Test 1: MoldUDP64, every case in the spec's table, back to back");
        start_test("vectors_directed.txt");
        send_all_packets(NO_GAPS);
        finish_test();

        // Test 2, AXI-Stream: an idle cycle before every word, so also inside every field
        $display("Test 2: AXI-Stream, an idle cycle before every word");
        start_test("vectors_directed.txt");
        send_all_packets(GAP_BEFORE_EVERY_WORD);
        finish_test();

        // Test 3, MoldUDP64: every header bit flipped, in good and in corrupted packets
        $display("Test 3: MoldUDP64, every header bit flipped, good and corrupted");
        start_test("vectors_header_flips.txt");
        send_all_packets(NO_GAPS);
        finish_test();

        // Test 4, MoldUDP64: a packet cut off at every length, good and corrupted
        $display("Test 4: MoldUDP64, a packet cut off at every length");
        start_test("vectors_cut_off.txt");
        send_all_packets(NO_GAPS);
        finish_test();

        // Test 5, register control: reset forgets a half-sent packet and the expected number
        $display("Test 5: register control, reset in the middle of a packet");
        start_test("vectors_directed.txt");
        for (int word_count = 1; word_count < packets[0].word_count; word_count++) begin
            send_words(1, 6, NO_GAPS);
            apply_reset();
            send_words(0, word_count, NO_GAPS);
            apply_reset();
            send_words(0, packets[0].word_count, NO_GAPS);
            packets_sent++;
        end
        finish_test();

        // Test 6, MoldUDP64: a long random run with random idle cycles
        $display("Test 6: MoldUDP64, long random run with random idle cycles");
        start_test("vectors_random.txt");
        send_all_packets(RANDOM_GAPS);
        finish_test();

        // Test 7, MoldUDP64: recorded NASDAQ packets, whole and with one lost
        $display("Test 7: MoldUDP64, recorded NASDAQ packets, whole and with one lost");
        load_packet_set("vectors_capture.txt", capture_found);
        if (capture_found) begin
            begin_loaded_test();
            send_all_packets(ONE_IDLE_IN_33);
            finish_test();
        end else begin
            $display("  SKIP  vectors_capture.txt is not present");
        end

        // Test 8, register control: a reset on every word, and 1 cycle after the last word
        $display("Test 8: register control, 1-cycle reset on every word of a packet");
        start_test("vectors_directed.txt");
        for (int word_index = 0; word_index < packets[2].word_count; word_index++) begin
            // Packet 2 is a gap, so a reset that comes too late leaves a count behind
            send_words(0, packets[0].word_count, NO_GAPS);
            send_words(1, packets[1].word_count, NO_GAPS);
            send_words(2, word_index + 1, NO_GAPS, word_index);
            packets_sent += 2;
        end
        send_words(0, packets[0].word_count, NO_GAPS);
        send_words(1, packets[1].word_count, NO_GAPS);
        send_words(2, packets[2].word_count, NO_GAPS);
        // The end of the packet is still on its way to the counters here
        send_words(0, 1, NO_GAPS, 0);
        send_words(0, packets[0].word_count, NO_GAPS);
        packets_sent += 4;
        finish_test();

        // Test 9, AXI-Stream: X on every input that has no meaning in that cycle
        $display("Test 9: AXI-Stream, X while tvalid is low and in unused bytes");
        drive_unknowns = 1'b1;
        start_test("vectors_cut_off.txt");
        send_all_packets(RANDOM_GAPS);
        finish_test();
        drive_unknowns = 1'b0;

        // Test 10, AXI-Stream: tuser before the last word does not make a packet bad
        $display("Test 10: AXI-Stream, tuser before the last word is ignored");
        random_early_tuser = 1'b1;
        start_test("vectors_directed.txt");
        send_all_packets(NO_GAPS);
        finish_test();
        random_early_tuser = 1'b0;

        // Test 11, AXI-Stream: 100 idle cycles before every word
        $display("Test 11: AXI-Stream, 100 idle cycles before every word");
        start_test("vectors_directed.txt");
        send_all_packets(LONG_PAUSES);
        finish_test();

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
