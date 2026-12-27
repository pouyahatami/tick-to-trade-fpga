// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Testbench that checks every output of itch_decode, with realign in front of it

`timescale 1ns / 1ps
`default_nettype none

module itch_decode_tb;

    import itch_pkg::*;

    `include "parser_driver.svh"

    logic [39:0][7:0] message;
    logic             message_valid;
    logic             message_done;
    logic [5:0]       bytes_arrived;
    logic [15:0]      message_length;
    logic [63:0]      message_sequence;
    logic             malformed;
    logic             packet_end;
    logic             packet_bad;

    logic             m_add_known;
    logic             m_shares_known;
    logic             m_operation_valid;
    operation_kind_t  m_kind;
    logic [63:0]      m_reference;
    logic [63:0]      m_new_reference;
    logic             m_is_buy;
    logic [31:0]      m_shares;
    logic [31:0]      m_price;
    logic [63:0]      m_message_sequence;
    logic             m_halted;
    logic             m_wrong_length;

    realign realign (
        .*,
        .m_message(message),
        .m_message_valid(message_valid),
        .m_message_done(message_done),
        .m_bytes_arrived(bytes_arrived),
        .m_message_length(message_length),
        .m_message_sequence(message_sequence),
        .m_malformed(malformed),
        .m_packet_end(packet_end),
        .m_packet_bad(packet_bad)
    );

    itch_decode dut (
        .*,
        .s_message(message),
        .s_message_valid(message_valid),
        .s_message_done(message_done),
        .s_bytes_arrived(bytes_arrived),
        .s_message_length(message_length),
        .s_message_sequence(message_sequence),
        .s_packet_end(packet_end)
    );

    // The word given to realign on the previous rising edge
    logic       previous_valid = 1'b0;
    logic       reset_seen = 1'b0;
    int         previous_packet_index;
    int         previous_word_index;
    // m_halted is a register, so it comes one cycle after the other outputs
    logic       expected_halted = 1'b0;

    // Only the fields that the operation uses have to be right
    function automatic logic are_fields_right(input word_t word);
        logic is_right;
        is_right = 1'b1;
        if (word.shares_known || (word.operation_valid && word.kind == ADD)) begin
            is_right = m_is_buy === word.is_buy && m_shares === word.shares;
        end
        if (word.add_known || word.shares_known || word.operation_valid) begin
            is_right = is_right && m_message_sequence === word.message_sequence;
        end
        if (word.operation_valid) begin
            is_right = is_right && m_kind === word.kind && m_reference === word.reference;
            if (word.kind != DELETE) is_right = is_right && m_shares === word.shares;
            if (word.kind inside {ADD, REPLACE}) is_right = is_right && m_price === word.price;
            if (word.kind == REPLACE) begin
                is_right = is_right && m_new_reference === word.new_reference;
            end
        end
        return is_right;
    endfunction

    task automatic check_word(input int packet_index, input int word_index);
        word_t      word;
        logic [4:0] actual_flags;
        logic [4:0] expected_flags;
        word = words[first_words[packet_index] + word_index];
        actual_flags = {m_add_known, m_shares_known, m_operation_valid, m_wrong_length, m_halted};
        expected_flags = {word.add_known, word.shares_known, word.operation_valid,
                          word.wrong_length, expected_halted};
        expected_halted = word.halted;
        words_checked++;
        if (actual_flags !== expected_flags || !are_fields_right(word)) begin
            report_wrong_word(
                packet_index, word_index,
                $sformatf("flags=%b kind=%0d ref=%h buy=%b shares=%0d price=%0d new_ref=%h",
                          actual_flags, m_kind, m_reference, m_is_buy, m_shares, m_price,
                          m_new_reference),
                $sformatf("flags=%b kind=%0d ref=%h buy=%b shares=%0d price=%0d new_ref=%h",
                          expected_flags, word.kind, word.reference, word.is_buy, word.shares,
                          word.price, word.new_reference));
        end
    endtask

    always @(posedge clk) begin
        if (previous_valid) begin
            check_word(previous_packet_index, previous_word_index);
        end else if (reset_seen && {m_add_known, m_shares_known, m_operation_valid, m_wrong_length,
                                    m_halted} !== {4'd0, expected_halted}) begin
            wrong_idle_cycles++;
        end
        reset_seen = reset_seen | rst;
        if (rst) expected_halted = 1'b0;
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
