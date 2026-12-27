// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Starts an order frame early and commits it once the price and every safety check allow the trade

`default_nettype none

module trigger
    import itch_pkg::*;
#(
    parameter int CYCLES_PER_SECOND = 161_132_813
) (
    input  var logic        clk,
    input  var logic        rst,

    input  var logic        cfg_armed,
    input  var logic        cfg_kill,
    input  var logic [1:0]  cfg_start_point,
    input  var logic [1:0]  cfg_start_delay,
    input  var logic [31:0] cfg_minimum_shares,
    input  var logic [31:0] cfg_order_shares,
    input  var logic [31:0] cfg_maximum_order_shares,
    input  var logic [31:0] cfg_maximum_price_step,
    input  var logic [31:0] cfg_maximum_frames,
    input  var logic [31:0] cfg_maximum_total_shares,

    input  var logic        s_add_known,
    input  var logic        s_shares_known,
    input  var logic        s_operation_valid,
    input  var operation_kind_t s_kind,
    input  var logic        s_is_buy,
    input  var logic [31:0] s_shares,
    input  var logic [31:0] s_price,
    input  var logic [31:0] s_message_sequence,
    input  var logic        s_halted,
    input  var logic        s_wrong_length,
    input  var logic        s_malformed,
    input  var logic        s_packet_end,
    input  var logic        s_packet_bad,
    input  var logic        s_gap,
    input  var logic        s_seq_error,

    input  var logic        s_fifo_overflow,
    input  var logic        s_bid_valid,
    input  var logic [31:0] s_bid_price,
    input  var logic        s_ask_valid,
    input  var logic [31:0] s_ask_price,
    input  var logic        s_book_ready,
    input  var logic        s_settled,
    input  var book_stale_t s_book_stale,

    // The order fields hold still from one go to the next, so the TX clock can read them
    output var logic        m_go_toggle,
    output var logic        m_commit,
    output var logic [31:0] m_order_price,
    output var logic [31:0] m_order_number,
    output var logic [31:0] m_order_sequence,

    output var logic        m_stale,
    output var feed_stale_t m_feed_stale,

    output var logic [31:0] cnt_go,
    output var logic [31:0] cnt_commit,
    output var logic [31:0] cnt_skipped,
    output var logic [31:0] cnt_rate_blocked,
    output var logic [31:0] cnt_unsettled,
    output var logic [31:0] cnt_price_blocked,
    output var logic [31:0] cnt_escaped,
    output var logic [31:0] cnt_total_blocked,
    output var logic [31:0] committed_shares
);

    localparam logic [1:0] START_ON_STOCK = 2'd0;
    localparam logic [1:0] START_ON_SHARES = 2'd1;

    // Each frame needs this long to leave before the next one may start
    localparam logic [4:0] CYCLES_BETWEEN_GOS = 5'd16;
    localparam logic [4:0] COMMIT_CYCLES = 5'd12;

    logic        problem_now;
    logic        may_send;
    logic        shares_pass;
    logic        price_arrives;
    logic        price_above_bid;
    logic        price_within_limit;
    logic        book_is_final;
    logic        price_passes;
    logic        commit_passes;
    logic        start_event;
    logic        start_is_delayed;
    logic        start_now;
    logic [2:0]  start_pipeline;
    logic        rate_allows;
    logic        spacing_allows;
    logic        total_allows;
    logic        book_is_crossed;
    logic        go;
    logic        commit_now;

    logic        order_size_passes;
    logic [32:0] highest_price;
    logic        settled_previous;
    logic        awaiting_price;
    logic        awaiting_price_now;
    logic [4:0]  cycles_since_go;
    logic [31:0] second_timer;
    logic [31:0] frames_this_second;
    logic [7:0]  commits_in_packet;

    // A problem blocks orders in the cycle it is seen, before it has been stored
    assign problem_now = s_wrong_length || s_malformed || s_packet_bad || s_gap || s_seq_error
                         || s_fifo_overflow || (s_book_stale != '0) || book_is_crossed;
    assign may_send = cfg_armed && !cfg_kill && !s_halted && s_book_ready && !m_stale
                      && !problem_now;

    assign shares_pass = s_is_buy && (s_shares >= cfg_minimum_shares);
    assign price_arrives = s_operation_valid && (s_kind == ADD);
    assign price_above_bid = s_bid_valid && (s_price > s_bid_price);
    assign price_within_limit = ({1'b0, s_price} <= highest_price);

    // highest_price is one cycle behind the best bid
    assign book_is_final = s_settled && settled_previous;
    assign price_passes = price_arrives && may_send && shares_pass && price_above_bid
                          && order_size_passes;
    assign commit_passes = price_passes && book_is_final && price_within_limit;

    always_comb begin
        case (cfg_start_point)
            START_ON_STOCK:  start_event = s_add_known;
            START_ON_SHARES: start_event = s_shares_known && shares_pass;
            default:         start_event = commit_passes;
        endcase
    end

    // Only a start on the stock can be too early for the price, so only that one can be delayed
    assign start_is_delayed = (cfg_start_point == START_ON_STOCK) && (cfg_start_delay != 2'd0);
    assign start_now = start_is_delayed ? start_pipeline[cfg_start_delay - 2'd1] : start_event;

    assign rate_allows = (frames_this_second < cfg_maximum_frames);
    assign spacing_allows = (cycles_since_go >= CYCLES_BETWEEN_GOS);
    assign go = start_now && may_send && spacing_allows && rate_allows && total_allows;

    assign awaiting_price_now = go || (awaiting_price && (cycles_since_go < COMMIT_CYCLES));
    assign commit_now = commit_passes && awaiting_price_now;

    // A commit reaches total_allows in 2 cycles, long before the next go can come
    always_ff @(posedge clk) begin
        if (rst) begin
            committed_shares <= 32'd0;
            total_allows <= 1'b0;
        end else begin
            committed_shares <= committed_shares + (commit_now ? cfg_order_shares : 32'd0);
            total_allows <= ({1'b0, committed_shares} + {1'b0, cfg_order_shares}
                             <= {1'b0, cfg_maximum_total_shares});
        end
    end

    // Orders can wait at crossing prices during a halt, so only a trading stock is checked
    always_ff @(posedge clk) begin
        if (rst) begin
            book_is_crossed <= 1'b0;
        end else begin
            book_is_crossed <= s_bid_valid && s_ask_valid && (s_bid_price >= s_ask_price)
                               && !s_halted;
        end
    end

    always_ff @(posedge clk) begin
        order_size_passes <= (cfg_order_shares <= cfg_maximum_order_shares);
        highest_price <= {1'b0, s_bid_price} + {1'b0, cfg_maximum_price_step};
        settled_previous <= s_settled;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            start_pipeline <= 3'b000;
        end else begin
            start_pipeline <= {start_pipeline[1:0], start_event};
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            m_go_toggle <= 1'b0;
            m_order_number <= 32'd0;
            cycles_since_go <= CYCLES_BETWEEN_GOS;
            awaiting_price <= 1'b0;
            m_commit <= 1'b0;
        end else begin
            if (go) begin
                m_go_toggle <= !m_go_toggle;
                m_order_number <= m_order_number + 32'd1;
                cycles_since_go <= 5'd1;
            end else if (cycles_since_go != CYCLES_BETWEEN_GOS) begin
                cycles_since_go <= cycles_since_go + 5'd1;
            end
            awaiting_price <= awaiting_price_now && !price_arrives && !s_packet_end;
            // A commit must never last into the next frame
            if (commit_now) begin
                m_commit <= 1'b1;
            end else if (cycles_since_go >= COMMIT_CYCLES) begin
                m_commit <= 1'b0;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (go) begin
            m_order_sequence <= s_message_sequence;
        end
        if (price_arrives && awaiting_price_now) begin
            m_order_price <= s_price;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            second_timer <= 32'd0;
            frames_this_second <= 32'd0;
        end else if (second_timer == 32'(CYCLES_PER_SECOND - 1)) begin
            second_timer <= 32'd0;
            frames_this_second <= 32'(go);
        end else begin
            second_timer <= second_timer + 32'd1;
            frames_this_second <= frames_this_second + 32'(go);
        end
    end

    // A gap counts only in a good packet, because a corrupted one can carry a wrong number
    always_ff @(posedge clk) begin
        if (rst) begin
            m_feed_stale <= '0;
            m_stale <= 1'b0;
        end else begin
            if (s_wrong_length) m_feed_stale.wrong_length <= 1'b1;
            if (s_malformed) m_feed_stale.malformed_packet <= 1'b1;
            if (s_packet_bad) m_feed_stale.bad_packet <= 1'b1;
            if (s_packet_end && !s_packet_bad && s_gap) m_feed_stale.sequence_gap <= 1'b1;
            if (s_packet_end && !s_packet_bad && s_seq_error) begin
                m_feed_stale.sequence_error <= 1'b1;
            end
            if (s_fifo_overflow) m_feed_stale.queue_overflow <= 1'b1;
            if (book_is_crossed) m_feed_stale.crossed_book <= 1'b1;
            m_stale <= m_stale || (m_feed_stale != '0) || (s_book_stale != '0) || s_wrong_length
                       || s_malformed || s_packet_bad || s_fifo_overflow || book_is_crossed
                       || (s_packet_end && (s_gap || s_seq_error));
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            commits_in_packet <= 8'd0;
            cnt_go <= 32'd0;
            cnt_commit <= 32'd0;
            cnt_skipped <= 32'd0;
            cnt_rate_blocked <= 32'd0;
            cnt_unsettled <= 32'd0;
            cnt_price_blocked <= 32'd0;
            cnt_escaped <= 32'd0;
            cnt_total_blocked <= 32'd0;
        end else begin
            commits_in_packet <= s_packet_end ? 8'd0 : commits_in_packet + 8'(commit_now);
            cnt_go <= cnt_go + 32'(go);
            cnt_commit <= cnt_commit + 32'(commit_now);
            cnt_skipped <= cnt_skipped + 32'(start_now && may_send && !spacing_allows);
            cnt_rate_blocked <= cnt_rate_blocked
                                + 32'(start_now && may_send && spacing_allows && !rate_allows);
            cnt_total_blocked <= cnt_total_blocked
                                 + 32'(start_now && may_send && spacing_allows && rate_allows
                                       && !total_allows);
            // The price cannot be judged while the best bid may still change
            cnt_unsettled <= cnt_unsettled
                             + 32'(price_arrives && may_send && shares_pass && !book_is_final);
            cnt_price_blocked <= cnt_price_blocked
                                 + 32'(price_passes && book_is_final && !price_within_limit);
            if (s_packet_bad) begin
                cnt_escaped <= cnt_escaped + 32'(commits_in_packet);
            end
        end
    end

endmodule

`default_nettype wire
