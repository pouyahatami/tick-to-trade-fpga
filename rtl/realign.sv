// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Splits each feed packet into its ITCH messages and places every message at byte 0

`default_nettype none

module realign (
    input  var logic             clk,
    input  var logic             rst,

    input  var logic [63:0]      s_axis_tdata,
    input  var logic [7:0]       s_axis_tkeep,
    input  var logic             s_axis_tvalid,
    input  var logic             s_axis_tlast,
    input  var logic             s_axis_tuser,

    // These belong to the word on the input now
    input  var logic             s_has_vlan_tag,
    input  var logic             s_count_arrives,
    input  var logic [15:0]      s_message_count,

    // These come 1 cycle after their word, so they belong to the word on the output now
    input  var logic             s_verdict_valid,
    input  var logic             s_forward,
    input  var logic [63:0]      s_sequence,

    output var logic [39:0][7:0] m_message,
    output var logic             m_message_valid,
    output var logic             m_message_done,
    output var logic [5:0]       m_bytes_arrived,
    output var logic [15:0]      m_message_length,
    output var logic [63:0]      m_message_sequence,

    output var logic             m_malformed,
    output var logic             m_packet_end,
    output var logic             m_packet_bad
);

    localparam logic [15:0] SHORTEST_MESSAGE = 16'd11;
    localparam logic [5:0]  MESSAGE_REGISTER_BYTES = 6'd40;
    localparam logic [2:0]  PAST_REGISTER_SLOT = 3'd5;

    // The first message's length follows the message count
    localparam logic [16:0] UNTAGGED_FIRST_LENGTH = 17'd7;
    localparam logic [16:0] TAGGED_FIRST_LENGTH = 17'd3;

    logic [7:0][7:0]  columns;
    logic [3:0]       valid_columns;

    // State from the previous word. next_length is the column of the next length field's second
    // byte, counted from the current word, so 0 means that the first byte was in the last word
    logic             parsing;
    logic [16:0]      next_length;
    logic [15:0]      messages_left;
    logic             in_message;
    logic [7:0]       last_column;
    logic [2:0]       message_phase;
    logic [2:0]       message_slot;
    logic [15:0]      message_length;
    logic             sequence_arrives;
    logic [63:0]      message_sequence;
    logic [6:0][7:0]  message_head;

    // The same state, or the values from the header in the word that holds the message count
    logic             parsing_now;
    logic [16:0]      next_length_now;
    logic [15:0]      messages_left_now;
    logic             in_message_now;
    logic [63:0]      message_sequence_now;

    // The outputs before the verdict of mold_rx, which can still cancel them
    logic             message_stored;
    logic             message_end_stored;
    logic             malformed_stored;
    logic             last_word_stored;
    logic             last_word_is_bad;

    logic             message_ends;
    logic             length_arrives;
    logic [15:0]      new_length;
    logic             length_too_short;
    logic             all_messages_done;
    logic             malformed;
    logic [16:0]      bytes_until_end;
    logic [3:0]       new_byte_count;
    logic [6:0]       bytes_arrived;
    logic [7:0][7:0]  rotated_columns;
    logic [7:0][2:0]  row_of_column;
    logic [6:0][7:0]  new_message_head;

    assign columns = s_axis_tdata;

    always_comb begin
        valid_columns = 4'd0;
        for (int column = 0; column < 8; column++) begin
            valid_columns += 4'(s_axis_tkeep[column]);
        end
    end

    always_comb begin
        if (s_count_arrives) begin
            parsing_now = (s_message_count != 16'd0);
            next_length_now = s_has_vlan_tag ? TAGGED_FIRST_LENGTH : UNTAGGED_FIRST_LENGTH;
            messages_left_now = s_message_count;
            in_message_now = 1'b0;
        end else begin
            parsing_now = parsing;
            next_length_now = next_length;
            messages_left_now = messages_left;
            in_message_now = in_message;
        end
    end

    // The message ends just before the first byte of the next length field
    assign bytes_until_end = next_length_now - 17'd1;
    assign message_ends = in_message_now && (bytes_until_end <= 17'(valid_columns));
    // Past the end of the packet this reads unused bytes, but then the packet is malformed anyway
    assign length_arrives = (messages_left_now != 16'd0) && (next_length_now < 17'd8);
    assign new_length = {(next_length_now == 17'd0) ? last_column
                                                    : columns[next_length_now[2:0] - 3'd1],
                         columns[next_length_now[2:0]]};
    assign length_too_short = length_arrives && (new_length < SHORTEST_MESSAGE);
    assign all_messages_done = (messages_left_now == 16'd0) && (!in_message_now || message_ends);
    assign malformed = parsing_now && (length_too_short || (s_axis_tlast && !all_messages_done));

    // Byte positions repeat every 8 bytes, so one rotation serves the whole message register
    always_comb begin
        for (int byte_index = 0; byte_index < 8; byte_index++) begin
            rotated_columns[byte_index] = columns[3'(byte_index) - message_phase];
            // The bytes before the phase belong to the next row of 8
            row_of_column[byte_index] = message_slot + 3'(3'(byte_index) < message_phase);
        end
        for (int byte_index = 0; byte_index < 7; byte_index++) begin
            new_message_head[byte_index] = columns[3'(byte_index) + next_length_now[2:0] + 3'd1];
        end
    end

    // The first message's number comes from mold_rx, one word after the count
    assign message_sequence_now = sequence_arrives ? s_sequence : message_sequence;

    assign new_byte_count = message_ends ? bytes_until_end[3:0] : valid_columns;
    assign bytes_arrived = {1'b0, message_slot, message_phase} + 7'(new_byte_count);

    always_ff @(posedge clk) begin
        if (rst) begin
            parsing <= 1'b0;
            in_message <= 1'b0;
            sequence_arrives <= 1'b0;
        end else if (s_axis_tvalid) begin
            parsing <= parsing_now && !malformed && !all_messages_done && !s_axis_tlast;
            in_message <= length_arrives || (in_message_now && !message_ends);
            sequence_arrives <= s_count_arrives;
        end
    end

    always_ff @(posedge clk) begin
        if (s_axis_tvalid) begin
            last_column <= columns[7];
            messages_left <= messages_left_now - 16'(length_arrives);
            message_sequence <= message_sequence_now + 64'(length_arrives);
            if (length_arrives) begin
                next_length <= next_length_now + 17'(new_length) + 17'd2 - 17'd8;
                message_length <= new_length;
                message_head <= new_message_head;
                message_phase <= 3'd7 - next_length_now[2:0];
                message_slot <= 3'd0;
            end else begin
                next_length <= next_length_now - 17'd8;
                if (message_slot != PAST_REGISTER_SLOT) begin
                    message_slot <= message_slot + 3'd1;
                end
            end
        end
    end

    // Bytes that share a word with the length field wait in message_head for the next word
    always_ff @(posedge clk) begin
        if (s_axis_tvalid && in_message) begin
            for (int column = 0; column < 8; column++) begin
                for (int row = 0; row < 5; row++) begin
                    if (row_of_column[column] == 3'(row)) begin
                        m_message[8 * row + column] <= rotated_columns[column];
                    end
                end
            end
            if (message_slot == 3'd0) begin
                for (int column = 0; column < 7; column++) begin
                    if (3'(column) < message_phase) begin
                        m_message[column] <= message_head[column];
                    end
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            message_stored <= 1'b0;
            message_end_stored <= 1'b0;
            malformed_stored <= 1'b0;
            last_word_stored <= 1'b0;
            last_word_is_bad <= 1'b0;
        end else begin
            message_stored <= s_axis_tvalid && parsing_now && in_message_now;
            message_end_stored <= s_axis_tvalid && parsing_now && message_ends;
            malformed_stored <= s_axis_tvalid && malformed;
            last_word_stored <= s_axis_tvalid && s_axis_tlast;
            last_word_is_bad <= s_axis_tvalid && s_axis_tlast && s_axis_tuser;
        end
    end

    assign m_message_valid = message_stored && s_forward;
    assign m_message_done = message_end_stored && s_forward;
    assign m_malformed = malformed_stored && s_forward;
    assign m_packet_end = last_word_stored && s_verdict_valid;
    assign m_packet_bad = last_word_is_bad && s_verdict_valid;

    always_ff @(posedge clk) begin
        if (s_axis_tvalid) begin
            m_bytes_arrived <= (bytes_arrived > 7'(MESSAGE_REGISTER_BYTES))
                               ? MESSAGE_REGISTER_BYTES : bytes_arrived[5:0];
            m_message_length <= message_length;
            m_message_sequence <= message_sequence_now;
        end
    end

endmodule

`default_nettype wire
