// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Reads the MoldUDP64 header of each feed packet and flags lost, repeated or invalid messages

`default_nettype none

module mold_rx (
    input  var logic        clk,
    input  var logic        rst,

    input  var logic [63:0] s_axis_tdata,
    // Only the last byte of the count matters
    /* verilator lint_off UNUSEDSIGNAL */
    input  var logic [7:0]  s_axis_tkeep,
    /* verilator lint_on UNUSEDSIGNAL */
    input  var logic        s_axis_tvalid,
    input  var logic        s_axis_tlast,
    input  var logic        s_axis_tuser,

    input  var logic        s_match_valid,
    input  var logic        s_match,
    input  var logic        s_has_vlan_tag,

    // These belong to the word on the input now
    output var logic        m_count_arrives,
    output var logic [15:0] m_message_count,

    // These come 1 cycle after the word they belong to
    output var logic        m_verdict_valid,
    output var logic        m_forward,
    output var logic [63:0] m_sequence,
    output var logic        m_gap,
    output var logic        m_repeat,
    output var logic        m_seq_error,
    output var logic        m_end_of_session,

    output var logic [31:0] cnt_gap,
    output var logic [31:0] cnt_lost_messages,
    output var logic [31:0] cnt_repeat,
    output var logic [31:0] cnt_seq_error,
    output var logic [31:0] cnt_corrupted
);

    localparam logic [15:0] END_OF_SESSION_COUNT = 16'hFFFF;

    // The message count is in word 7, or word 8 with a VLAN tag. The word counter stops at 9
    localparam logic [3:0] UNTAGGED_COUNT_WORD = 4'd7;
    localparam logic [3:0] TAGGED_COUNT_WORD = 4'd8;
    localparam logic [3:0] PAST_HEADERS_WORD = 4'd9;

    logic [3:0]  word_index;
    logic [3:0]  count_word;
    logic        is_feed_packet;
    logic        count_arrived;
    logic        ended_before_count;

    // The session is only compared, so it stays in bus byte order
    logic [79:0] packet_session;
    logic [63:0] saved_sequence;
    logic [63:0] tdata_big_endian;
    logic [63:0] sequence_number;
    logic [15:0] count_field;
    logic [15:0] message_count;

    logic        first_packet_seen;
    logic [79:0] expected_session;
    logic [63:0] expected_sequence;
    logic [63:0] end_sequence;
    logic        wrong_session;
    logic        too_high;
    logic        too_low;
    logic        partly_new;
    logic        gap;
    logic        is_repeat;
    logic        seq_error;

    logic [15:0] saved_message_count;
    logic        last_word_stored;
    logic        last_word_is_bad;
    logic        packet_ended;
    logic        good_packet_ended;

    // Numbers arrive most significant byte first, and the first byte is in the low bits
    assign tdata_big_endian = {<<8{s_axis_tdata}};

    assign count_word = s_has_vlan_tag ? TAGGED_COUNT_WORD : UNTAGGED_COUNT_WORD;
    assign is_feed_packet = s_match_valid && s_match;
    assign count_arrived = (word_index == count_word)
                           && (s_has_vlan_tag ? s_axis_tkeep[1] : s_axis_tkeep[5]);
    assign ended_before_count = s_axis_tlast && (word_index <= count_word) && !count_arrived;

    always_comb begin
        if (s_has_vlan_tag) begin
            sequence_number = saved_sequence;
            count_field = tdata_big_endian[63:48];
        end else begin
            sequence_number = {saved_sequence[63:32], tdata_big_endian[63:32]};
            count_field = tdata_big_endian[31:16];
        end
    end

    assign message_count = (count_field == END_OF_SESSION_COUNT) ? 16'd0 : count_field;

    assign end_sequence = sequence_number + 64'(message_count);

    // Any number and session are right until a good packet has set them
    assign wrong_session = first_packet_seen && (packet_session != expected_session);
    assign too_high = first_packet_seen && (sequence_number > expected_sequence);
    assign too_low = first_packet_seen && (sequence_number < expected_sequence);
    assign partly_new = (end_sequence > expected_sequence);
    assign gap = !wrong_session && too_high;
    assign is_repeat = !wrong_session && too_low && !partly_new;
    assign seq_error = wrong_session || (too_low && partly_new);

    assign m_count_arrives = count_arrived;
    assign m_message_count = message_count;

    assign packet_ended = last_word_stored && m_verdict_valid;
    assign good_packet_ended = packet_ended && !last_word_is_bad;

    always_ff @(posedge clk) begin
        last_word_is_bad <= s_axis_tuser;
        if (rst) begin
            last_word_stored <= 1'b0;
        end else begin
            last_word_stored <= s_axis_tvalid && s_axis_tlast;
        end
    end

    // Hold everything while tvalid is low, because the packet may continue after the gap
    always_ff @(posedge clk) begin
        if (rst) begin
            word_index <= 4'd0;
        end else if (s_axis_tvalid) begin
            if (s_axis_tlast) begin
                word_index <= 4'd0;
            end else if (word_index != PAST_HEADERS_WORD) begin
                word_index <= word_index + 4'd1;
            end
        end
    end

    // Save the header fields that arrive before the word with the count
    always_ff @(posedge clk) begin
        if (s_axis_tvalid) begin
            case ({s_has_vlan_tag, word_index})
                {1'b0, 4'd5}: packet_session[47:0] <= s_axis_tdata[63:16];
                {1'b0, 4'd6}: begin
                    packet_session[79:48] <= s_axis_tdata[31:0];
                    saved_sequence[63:32] <= tdata_big_endian[31:0];
                end
                {1'b1, 4'd5}: packet_session[15:0] <= s_axis_tdata[63:48];
                {1'b1, 4'd6}: packet_session[79:16] <= s_axis_tdata;
                {1'b1, 4'd7}: saved_sequence <= tdata_big_endian;
                default: ;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            m_verdict_valid <= 1'b0;
            m_forward <= 1'b0;
            m_gap <= 1'b0;
            m_repeat <= 1'b0;
            m_seq_error <= 1'b0;
            m_end_of_session <= 1'b0;
        end else if (s_axis_tvalid) begin
            if (is_feed_packet && count_arrived) begin
                m_verdict_valid <= 1'b1;
                m_forward <= !is_repeat && !seq_error;
                m_gap <= gap;
                m_repeat <= is_repeat;
                m_seq_error <= seq_error;
                m_end_of_session <= (count_field == END_OF_SESSION_COUNT);
            end else if (word_index <= count_word) begin
                m_verdict_valid <= is_feed_packet && ended_before_count;
                m_forward <= 1'b0;
                m_gap <= 1'b0;
                m_repeat <= 1'b0;
                m_seq_error <= is_feed_packet && ended_before_count;
                m_end_of_session <= 1'b0;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (s_axis_tvalid && count_arrived) begin
            m_sequence <= sequence_number;
            saved_message_count <= message_count;
        end
    end

    // This runs one cycle after the last word, long before the next packet's count arrives
    always_ff @(posedge clk) begin
        if (rst) begin
            first_packet_seen <= 1'b0;
        end else if (good_packet_ended && m_forward) begin
            first_packet_seen <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (good_packet_ended && m_forward) begin
            expected_session <= packet_session;
            expected_sequence <= m_sequence + 64'(saved_message_count);
        end
    end

    // A corrupted packet can carry a wrong number, so only good packets count as lost or repeated
    always_ff @(posedge clk) begin
        if (rst) begin
            cnt_gap <= 32'd0;
            cnt_lost_messages <= 32'd0;
            cnt_repeat <= 32'd0;
            cnt_seq_error <= 32'd0;
            cnt_corrupted <= 32'd0;
        end else if (packet_ended) begin
            if (last_word_is_bad) begin
                cnt_corrupted <= cnt_corrupted + 32'd1;
            end else begin
                cnt_repeat <= cnt_repeat + 32'(m_repeat);
                cnt_seq_error <= cnt_seq_error + 32'(m_seq_error);
                if (m_gap) begin
                    cnt_gap <= cnt_gap + 32'd1;
                    cnt_lost_messages <= cnt_lost_messages
                                         + (m_sequence[31:0] - expected_sequence[31:0]);
                end
            end
        end
    end

endmodule

`default_nettype wire
