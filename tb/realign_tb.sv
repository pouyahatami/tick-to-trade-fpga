// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks every output word of realign against the parser packet sets

`timescale 1ns / 1ps
`default_nettype none

module realign_tb;

    `include "parser_driver.svh"

    logic [39:0][7:0] m_message;
    logic             m_message_valid;
    logic             m_message_done;
    logic [5:0]       m_bytes_arrived;
    logic [15:0]      m_message_length;
    logic [63:0]      m_message_sequence;
    logic             m_malformed;
    logic             m_packet_end;
    logic             m_packet_bad;

    realign dut (.*);

    // The word given to the design on the previous rising edge
    logic previous_valid = 1'b0;
    logic reset_seen = 1'b0;
    int   previous_packet_index;
    int   previous_word_index;

    // The register must hold every byte of the message that has arrived, starting at byte 0
    function automatic int count_wrong_bytes(input int packet_index, input word_t word);
        int         wrong_bytes;
        int         packet_byte;
        logic [7:0] expected_byte;
        wrong_bytes = 0;
        for (int byte_index = 0; byte_index < word.bytes_arrived; byte_index++) begin
            packet_byte = word.first_byte + byte_index;
            expected_byte = words[first_words[packet_index] + packet_byte / 8]
                            .tdata[8 * (packet_byte % 8) +: 8];
            if (m_message[byte_index] !== expected_byte) wrong_bytes++;
        end
        return wrong_bytes;
    endfunction

    task automatic check_word(input int packet_index, input int word_index);
        packet_t packet;
        word_t word;
        logic  is_last;
        logic  has_verdict;
        logic  is_right;
        int    wrong_bytes;
        packet = packets[packet_index];
        word = words[first_words[packet_index] + word_index];
        is_last = word_index == packet.word_count - 1;
        has_verdict = word_index >= packet.verdict_word;
        wrong_bytes = word.message_valid ? count_wrong_bytes(packet_index, word) : 0;
        is_right = {m_message_valid, m_message_done, m_malformed, m_packet_end, m_packet_bad}
                   === {word.message_valid, word.message_done, word.malformed,
                        is_last && has_verdict, is_last && has_verdict && packet.bad_frame};
        if (word.message_valid) begin
            is_right = is_right && wrong_bytes == 0 && m_bytes_arrived === word.bytes_arrived
                       && m_message_length === word.message_length
                       && m_message_sequence === word.message_sequence;
        end
        words_checked++;
        if (!is_right) begin
            report_wrong_word(
                packet_index, word_index,
                $sformatf("valid=%b done=%b arrived=%0d length=%0d malformed=%b wrong_bytes=%0d",
                          m_message_valid, m_message_done, m_bytes_arrived, m_message_length,
                          m_malformed, wrong_bytes),
                $sformatf("valid=%b done=%b arrived=%0d length=%0d malformed=%b wrong_bytes=0",
                          word.message_valid, word.message_done, word.bytes_arrived,
                          word.message_length, word.malformed));
        end
    endtask

    always @(posedge clk) begin
        if (previous_valid) begin
            check_word(previous_packet_index, previous_word_index);
        end else if (reset_seen && {m_message_valid, m_message_done, m_malformed, m_packet_end,
                                    m_packet_bad} !== 5'd0) begin
            wrong_idle_cycles++;
        end
        reset_seen = reset_seen | rst;
        previous_valid = s_axis_tvalid && !rst;
        previous_packet_index = driven_packet_index;
        previous_word_index = driven_word_index;
    end

    initial begin
        run_all_tests();
        $finish;
    end

endmodule

`default_nettype wire
