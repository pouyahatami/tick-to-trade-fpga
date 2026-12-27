// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks pkt_filter against the packet sets written by make_test_vectors.py

`timescale 1ns / 1ps
`default_nettype none

module pkt_filter_tb;

    // The RX clock of the 10 Gb/s MAC, 161.13 MHz
    localparam realtime CLOCK_PERIOD = 6.206ns;
    localparam int NO_RESET = -1;
    localparam int LARGEST_SET_PRINTED_IN_FULL = 40;
    localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;

    typedef enum {
        NO_GAPS,
        GAPS_AROUND_PORT_WORDS,
        ONE_IDLE_IN_33,
        RANDOM_GAPS,
        LONG_PAUSES
    } gap_mode_t;

    typedef struct {
        string description;
        int    first_word;
        int    word_count;
        int    verdict_word;
        logic  expected_match;
        logic  expected_vlan_tag;
    } packet_t;

    logic        clk = 1'b0;
    logic        rst = 1'b1;
    logic [63:0] s_axis_tdata = '0;
    logic [7:0]  s_axis_tkeep = '0;
    logic        s_axis_tvalid = 1'b0;
    logic        s_axis_tlast = 1'b0;
    logic [31:0] cfg_dst_ip = '0;
    logic [15:0] cfg_dst_port = '0;
    logic        m_match_valid;
    logic        m_match;
    logic        m_has_vlan_tag;
    logic [31:0] cnt_match;
    logic [31:0] cnt_drop;

    pkt_filter dut (.*);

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

    int expected_match_count = 0;
    int expected_drop_count = 0;
    int packets_sent = 0;

    // What the design was given on the previous rising edge, and its match for that word. The match
    // must be there with the word, and the VLAN tag and the counters one cycle later
    logic        reset_seen = 1'b0;
    logic        previous_rst;
    logic        previous_tvalid;
    logic        previous_match_valid;
    logic        previous_match;
    int          previous_packet_index;
    int          previous_word_index;

    // The counts must include a packet from the cycle its verdict word leaves the design
    int current_expected_match_count = 0;
    int current_expected_drop_count = 0;

    // What the monitor has seen of the packet that is leaving the design
    int   observed_verdict_word;
    logic observed_match;
    logic observed_vlan_tag;
    logic observed_verdict_held;

    int cycles_compared = 0;
    int counter_mismatches = 0;
    int packets_checked = 0;
    int wrong_verdicts = 0;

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

    // Large sets print only their first failures, and finish_test prints their total
    task automatic check_packet_verdict(input packet_t packet);
        string actual_text;
        actual_text = $sformatf("match=%b vlan_tag=%b verdict_word=%0d held=%b",
                                observed_match, observed_vlan_tag, observed_verdict_word,
                                observed_verdict_held);
        total_checks++;
        packets_checked++;
        if (observed_match === packet.expected_match
            && observed_vlan_tag === packet.expected_vlan_tag
            && observed_verdict_word == packet.verdict_word
            && observed_verdict_held === 1'b1) begin
            if (packets.size() <= LARGEST_SET_PRINTED_IN_FULL) begin
                $display("  pass  %s: %s", packet.description, actual_text);
            end
        end else begin
            failed_checks++;
            wrong_verdicts++;
            if (packets.size() <= LARGEST_SET_PRINTED_IN_FULL
                || wrong_verdicts <= LARGEST_FAILURE_COUNT_PRINTED) begin
                $display("  FAIL  %s: %s, expected match=%b vlan_tag=%b verdict_word=%0d held=1",
                         packet.description, actual_text, packet.expected_match,
                         packet.expected_vlan_tag, packet.verdict_word);
            end
        end
    endtask

    task automatic compare_counters_with_verdicts_sent();
        cycles_compared++;
        if (previous_rst) begin
            current_expected_match_count = 0;
            current_expected_drop_count = 0;
        end else if (previous_tvalid
                     && previous_word_index == packets[previous_packet_index].verdict_word) begin
            if (packets[previous_packet_index].expected_match) current_expected_match_count++;
            else current_expected_drop_count++;
        end
        if (cnt_match !== current_expected_match_count
            || cnt_drop !== current_expected_drop_count) begin
            counter_mismatches++;
        end
    endtask

    task automatic observe_verdict(input packet_t packet, input int word_index);
        if (word_index == 0) begin
            observed_verdict_word = -1;
            observed_match = 1'bx;
            observed_vlan_tag = 1'bx;
            observed_verdict_held = 1'b1;
        end
        if (observed_verdict_word >= 0) begin
            if ({previous_match_valid, previous_match, m_has_vlan_tag}
                !== {1'b1, observed_match, observed_vlan_tag}) begin
                observed_verdict_held = 1'b0;
            end
        end else if (previous_match_valid !== 1'b0) begin
            observed_verdict_word = word_index;
            observed_match = previous_match;
            observed_vlan_tag = m_has_vlan_tag;
            observed_verdict_held = previous_match_valid;
        end
        if (word_index == packet.word_count - 1) begin
            check_packet_verdict(packet);
        end
    endtask

    always @(posedge clk) begin
        if (reset_seen) begin
            compare_counters_with_verdicts_sent();
            if (previous_tvalid && !previous_rst) begin
                observe_verdict(packets[previous_packet_index], previous_word_index);
            end
        end
        reset_seen = reset_seen | rst;
        previous_rst = rst;
        previous_tvalid = s_axis_tvalid;
        previous_match_valid = m_match_valid;
        previous_match = m_match;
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
            s_axis_tlast = 1'($urandom);
            if (drive_unknowns) {s_axis_tdata, s_axis_tkeep, s_axis_tlast} = 'x;
            words_since_idle = 0;
        end
    endtask

    task automatic send_gap_before_word(input int word_index, input gap_mode_t gap_mode);
        case (gap_mode)
            GAPS_AROUND_PORT_WORDS:
                if (word_index inside {[3:6]}) send_idle_cycles(word_index - 2);
            ONE_IDLE_IN_33:
                if (words_since_idle == 32) send_idle_cycles(1);
            RANDOM_GAPS:
                if ($urandom_range(2) == 0) send_idle_cycles($urandom_range(3, 1));
            LONG_PAUSES:
                send_idle_cycles(100);
            default: ;
        endcase
    endtask

    // A reset on one of the words lasts 1 cycle, so the next word already counts again
    task automatic send_words(input int packet_index, input int word_count,
                              input gap_mode_t gap_mode, input int reset_word_index = NO_RESET);
        packet_t packet;
        packet = packets[packet_index];
        for (int word_index = 0; word_index < word_count; word_index++) begin
            send_gap_before_word(word_index, gap_mode);
            @(negedge clk);
            s_axis_tvalid = 1'b1;
            s_axis_tdata = tdata_words[packet.first_word + word_index];
            s_axis_tkeep = tkeep_words[packet.first_word + word_index];
            s_axis_tlast = word_index == packet.word_count - 1;
            rst = word_index == reset_word_index;
            if (rst) {expected_match_count, expected_drop_count} = '0;
            for (int column = 0; column < 8; column++) begin
                if (drive_unknowns && !s_axis_tkeep[column]) s_axis_tdata[8 * column +: 8] = 'x;
            end
            driven_packet_index = packet_index;
            driven_word_index = word_index;
            words_since_idle++;
        end
    endtask

    task automatic send_packet(input int packet_index, input gap_mode_t gap_mode);
        send_words(packet_index, packets[packet_index].word_count, gap_mode);
        packets_sent++;
        if (packets[packet_index].expected_match) expected_match_count++;
        else expected_drop_count++;
    endtask

    task automatic send_all_packets(input gap_mode_t gap_mode, input int idle_cycles_between);
        foreach (packets[packet_index]) begin
            send_packet(packet_index, gap_mode);
            send_idle_cycles(idle_cycles_between);
        end
    endtask

    task automatic apply_reset();
        send_idle_cycles(1);
        rst = 1'b1;
        send_idle_cycles(2);
        rst = 1'b0;
        expected_match_count = 0;
        expected_drop_count = 0;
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
        logic [31:0] feed_ip;
        logic [15:0] feed_port;
        logic [63:0] tdata;
        logic [7:0]  tkeep;
        if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/pkt_filter";
        file_path = {directory, "/", file_name};
        file_handle = $fopen(file_path, "r");
        file_found = file_handle != 0;
        if (!file_found) return;

        packets.delete();
        tdata_words.delete();
        tkeep_words.delete();
        if ($sscanf(read_line(file_handle, file_path), "%h %h", feed_ip, feed_port) != 2
            || $sscanf(read_line(file_handle, file_path), "%d", packet_count) != 1) begin
            $fatal(1, "%s has a malformed header", file_path);
        end
        cfg_dst_ip = feed_ip;
        cfg_dst_port = feed_port;
        repeat (packet_count) begin
            packet.description = read_line(file_handle, file_path);
            packet.first_word = tdata_words.size();
            if ($sscanf(read_line(file_handle, file_path), "%d %b %b %d", packet.word_count,
                        packet.expected_match, packet.expected_vlan_tag,
                        packet.verdict_word) != 4) begin
                $fatal(1, "%s has a malformed packet: %s", file_path, packet.description);
            end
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

    task automatic start_test(input string file_name);
        logic file_found;
        load_packet_set(file_name, file_found);
        if (!file_found) $fatal(1, "%s is missing. Run make_test_vectors.py first", file_name);
        begin_loaded_test();
    endtask

    task automatic begin_loaded_test();
        apply_reset();
        cycles_compared = 0;
        counter_mismatches = 0;
        packets_sent = 0;
        packets_checked = 0;
        wrong_verdicts = 0;
    endtask

    task automatic check_counters(input string check_name);
        send_idle_cycles(4);
        @(posedge clk);
        check_equal({check_name, ", cnt_match"}, cnt_match, expected_match_count);
        check_equal({check_name, ", cnt_drop"}, cnt_drop, expected_drop_count);
    endtask

    task automatic finish_test();
        check_counters("end of test");
        check_equal("packets checked", packets_checked, packets_sent);
        $display("  %s  wrong verdicts: %0d of %0d", wrong_verdicts == 0 ? "pass" : "FAIL",
                 wrong_verdicts, packets_checked);
        check_equal($sformatf("cycles of %0d where the counters do not include the verdict sent",
                              cycles_compared), counter_mismatches, 0);
    endtask

    initial begin
        logic  capture_found;
        string tail_set_names[2];
        tail_set_names = '{"vectors_tails_untagged.txt", "vectors_tails_tagged.txt"};

        // Test 1, Ethernet, IPv4 and UDP: each directed packet sent alone
        $display("Test 1: Ethernet, IPv4 and UDP, each directed packet sent alone");
        start_test("vectors_directed.txt");
        send_all_packets(NO_GAPS, 8);
        finish_test();

        // Test 2, Ethernet, IPv4 and UDP: the directed packets sent back to back
        $display("Test 2: Ethernet, IPv4 and UDP, directed packets sent back to back");
        start_test("vectors_directed.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();

        // Test 3, AXI-Stream: idle cycles before each of words 3 to 6, around the IP and port
        $display("Test 3: AXI-Stream, idle cycles around the IP and port words");
        start_test("vectors_directed.txt");
        send_all_packets(GAPS_AROUND_PORT_WORDS, 0);
        finish_test();

        // Test 4, AXI-Stream: one idle cycle in 33, as the MAC delivers a full link
        $display("Test 4: AXI-Stream, one idle cycle in 33");
        start_test("vectors_directed.txt");
        send_all_packets(ONE_IDLE_IN_33, 0);
        finish_test();

        // Test 5, AXI-Stream: random idle cycles inside and between packets
        $display("Test 5: AXI-Stream, random idle cycles");
        start_test("vectors_directed.txt");
        send_all_packets(RANDOM_GAPS, 0);
        finish_test();

        // Test 6, Ethernet, IPv4 and UDP: every header bit flipped and every cut-off length
        $display("Test 6: Ethernet, IPv4 and UDP, every header bit flipped, every cut-off length");
        start_test("vectors_header_sweep.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();

        // Test 7, register control: a second feed address and port
        $display("Test 7: register control, a second feed address and port");
        start_test("vectors_second_feed.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();

        // Test 8, register control: reset clears the counters and forgets a half-sent packet
        $display("Test 8: register control, reset clears the counters and a half-sent packet");
        start_test("vectors_directed.txt");
        send_all_packets(NO_GAPS, 0);
        check_counters("before reset");
        apply_reset();
        check_counters("after reset");
        send_words(0, 3, NO_GAPS);
        apply_reset();
        send_packet(0, NO_GAPS);
        finish_test();

        // Test 9, Ethernet, IPv4 and UDP: a long random run with random idle cycles
        $display("Test 9: Ethernet, IPv4 and UDP, long random run with random idle cycles");
        start_test("vectors_random.txt");
        send_all_packets(RANDOM_GAPS, 0);
        finish_test();

        // Test 10, Ethernet, IPv4 and UDP: recorded NASDAQ packets, if the capture is present
        $display("Test 10: Ethernet, IPv4 and UDP, recorded NASDAQ packets");
        load_packet_set("vectors_capture.txt", capture_found);
        if (capture_found) begin
            begin_loaded_test();
            send_all_packets(ONE_IDLE_IN_33, 0);
            finish_test();
        end else begin
            $display("  SKIP  vectors_capture.txt is not present");
        end

        // Test 11, register control: a reset on every word, released in the middle of the packet
        $display("Test 11: register control, 1-cycle reset on every word of a packet");
        foreach (tail_set_names[set_index]) begin
            start_test(tail_set_names[set_index]);
            for (int word_count = 1; word_count < packets.size(); word_count++) begin
                send_packet(0, NO_GAPS);
                send_words(0, word_count, NO_GAPS, word_count - 1);
                // The rest of the packet looks like a packet of its own
                send_packet(word_count, NO_GAPS);
                send_packet(0, NO_GAPS);
            end
            finish_test();
        end

        // Test 12, AXI-Stream: X on every input that has no meaning in that cycle
        $display("Test 12: AXI-Stream, X while tvalid is low and in unused bytes");
        drive_unknowns = 1'b1;
        start_test("vectors_header_sweep.txt");
        send_all_packets(RANDOM_GAPS, 0);
        finish_test();
        drive_unknowns = 1'b0;

        // Test 13, AXI-Stream: 100 idle cycles before every word
        $display("Test 13: AXI-Stream, 100 idle cycles before every word");
        start_test("vectors_directed.txt");
        send_all_packets(LONG_PAUSES, 0);
        finish_test();

        // Test 14, Ethernet: the longest packets, 1-byte packets, other tags and hidden headers
        $display("Test 14: Ethernet, longest and shortest packets, other tags, hidden headers");
        start_test("vectors_edge.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();

        // Test 15, IPv4 and UDP: a feed address and port of all 0 bits, then of all 1 bits
        $display("Test 15: IPv4 and UDP, feed address and port of all 0 and all 1 bits");
        start_test("vectors_zero_feed.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();
        start_test("vectors_ones_feed.txt");
        send_all_packets(NO_GAPS, 0);
        finish_test();

        $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
                 failed_checks, total_checks);
        $finish;
    end

endmodule

`default_nettype wire
