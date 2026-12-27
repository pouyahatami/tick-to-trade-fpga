// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Connects every block between the Ethernet receiver and the Ethernet transmitter

`default_nettype none

module tick_to_trade_core
    import itch_pkg::*;
    import settings_pkg::*;
#(
    parameter int CYCLES_PER_SECOND = 161_132_813
) (
    input  var logic         rx_clk,
    input  var logic         rx_rst,
    input  var logic         tx_clk,
    input  var logic         tx_rst,

    input  var logic [63:0]  s_axis_tdata,
    input  var logic [7:0]   s_axis_tkeep,
    input  var logic         s_axis_tvalid,
    input  var logic         s_axis_tlast,
    input  var logic         s_axis_tuser,

    output var logic [63:0]  m_axis_tdata,
    output var logic [7:0]   m_axis_tkeep,
    output var logic         m_axis_tvalid,
    input  var logic         m_axis_tready,
    output var logic         m_axis_tlast,
    output var logic         m_axis_tuser,

    input  var rx_settings_t cfg_rx,
    input  var tx_settings_t cfg_tx,
    input  var logic [31:0]  cfg_order_shares,
    // These two must already be in the rx_clk domain
    input  var logic         cfg_armed,
    input  var logic         cfg_kill,

    output var logic         halted,
    output var logic         book_ready,
    output var logic         stale,
    output var feed_stale_t  feed_stale_reasons,
    output var book_stale_t  book_stale_reasons,
    output var logic         bid_valid,
    output var logic [31:0]  bid_price,
    output var logic         ask_valid,
    output var logic [31:0]  ask_price,
    // These mark the start and the end of the latency measurement
    output var logic         commit,
    output var logic         exchange_toggle,
    output var rx_counters_t rx_counters,
    output var tx_counters_t tx_counters
);

    // These go from pkt_filter to mold_rx and realign, which read the same input word
    logic             match_valid;
    logic             match;
    logic             has_vlan_tag;

    // These go from mold_rx to realign and trigger
    logic             count_arrives;
    logic [15:0]      message_count;
    logic             verdict_valid;
    logic             forward;
    logic [63:0]      first_sequence;
    logic             gap;
    logic             seq_error;

    // These go from realign to itch_decode and trigger
    logic [39:0][7:0] message;
    logic             message_valid;
    logic             message_done;
    logic [5:0]       bytes_arrived;
    logic [15:0]      message_length;
    logic [63:0]      message_sequence;
    logic             malformed;
    logic             packet_end;
    logic             packet_bad;

    // These go from itch_decode to op_fifo and trigger
    logic             add_known;
    logic             shares_known;
    logic             operation_valid;
    operation_t       operation;
    // The order frame carries only the low 32 bits
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0]      operation_sequence;
    /* verilator lint_on UNUSEDSIGNAL */
    logic             wrong_length;

    // These connect op_fifo and book_core, and tell trigger about both
    logic             queued_valid;
    logic             queued_ready;
    operation_t       queued_operation;
    logic             fifo_overflow;
    logic             settled;

    // These go from trigger to order_tx, from the RX clock to the TX clock
    logic             go_toggle;
    logic [31:0]      order_price;
    logic [31:0]      order_number;
    logic [31:0]      order_sequence;

    pkt_filter pkt_filter (
        .*,
        .clk(rx_clk),
        .rst(rx_rst),
        .cfg_dst_ip(cfg_rx.feed_ip),
        .cfg_dst_port(cfg_rx.feed_port),
        .m_match_valid(match_valid),
        .m_match(match),
        .m_has_vlan_tag(has_vlan_tag),
        .cnt_match(rx_counters.match),
        .cnt_drop(rx_counters.drop)
    );

    mold_rx mold_rx (
        .*,
        .clk(rx_clk),
        .rst(rx_rst),
        .s_match_valid(match_valid),
        .s_match(match),
        .s_has_vlan_tag(has_vlan_tag),
        .m_count_arrives(count_arrives),
        .m_message_count(message_count),
        .m_verdict_valid(verdict_valid),
        .m_forward(forward),
        .m_sequence(first_sequence),
        .m_gap(gap),
        /* verilator lint_off PINCONNECTEMPTY */
        .m_repeat(),
        .m_seq_error(seq_error),
        .m_end_of_session(),
        /* verilator lint_on PINCONNECTEMPTY */
        .cnt_gap(rx_counters.gap),
        .cnt_lost_messages(rx_counters.lost_messages),
        .cnt_repeat(rx_counters.repeated),
        .cnt_seq_error(rx_counters.seq_error),
        .cnt_corrupted(rx_counters.corrupted)
    );

    realign realign (
        .*,
        .clk(rx_clk),
        .rst(rx_rst),
        .s_has_vlan_tag(has_vlan_tag),
        .s_count_arrives(count_arrives),
        .s_message_count(message_count),
        .s_verdict_valid(verdict_valid),
        .s_forward(forward),
        .s_sequence(first_sequence),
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

    itch_decode itch_decode (
        .clk(rx_clk),
        .rst(rx_rst),
        .cfg_stock_number(cfg_rx.stock_number),
        .s_message(message),
        .s_message_valid(message_valid),
        .s_message_done(message_done),
        .s_bytes_arrived(bytes_arrived),
        .s_message_length(message_length),
        .s_message_sequence(message_sequence),
        .s_packet_end(packet_end),
        .m_add_known(add_known),
        .m_shares_known(shares_known),
        .m_operation_valid(operation_valid),
        .m_kind(operation.kind),
        .m_reference(operation.reference),
        .m_new_reference(operation.new_reference),
        .m_is_buy(operation.is_buy),
        .m_shares(operation.shares),
        .m_price(operation.price),
        .m_message_sequence(operation_sequence),
        .m_halted(halted),
        .m_wrong_length(wrong_length)
    );

    op_fifo op_fifo (
        .clk(rx_clk),
        .rst(rx_rst),
        .s_operation_valid(operation_valid),
        .s_operation(operation),
        .m_operation_valid(queued_valid),
        .m_operation_ready(queued_ready),
        .m_operation(queued_operation),
        .overflow(fifo_overflow)
    );

    book_core book_core (
        .clk(rx_clk),
        .rst(rx_rst),
        .cfg_window_base(cfg_rx.window_base),
        .s_operation_valid(queued_valid),
        .s_operation_ready(queued_ready),
        .s_operation(queued_operation),
        .m_bid_valid(bid_valid),
        .m_bid_price(bid_price),
        .m_ask_valid(ask_valid),
        .m_ask_price(ask_price),
        .m_book_ready(book_ready),
        .m_settled(settled),
        .m_stale_reasons(book_stale_reasons)
    );

    trigger #(
        .CYCLES_PER_SECOND(CYCLES_PER_SECOND)
    ) trigger (
        .*,
        .clk(rx_clk),
        .rst(rx_rst),
        .cfg_start_point(cfg_rx.start_point),
        .cfg_start_delay(cfg_rx.start_delay),
        .cfg_minimum_shares(cfg_rx.minimum_shares),
        .cfg_maximum_order_shares(cfg_rx.maximum_order_shares),
        .cfg_maximum_price_step(cfg_rx.maximum_price_step),
        .cfg_maximum_frames(cfg_rx.maximum_frames),
        .cfg_maximum_total_shares(cfg_rx.maximum_total_shares),
        .s_add_known(add_known),
        .s_shares_known(shares_known),
        .s_operation_valid(operation_valid),
        .s_kind(operation.kind),
        .s_is_buy(operation.is_buy),
        .s_shares(operation.shares),
        .s_price(operation.price),
        .s_message_sequence(operation_sequence[31:0]),
        .s_halted(halted),
        .s_wrong_length(wrong_length),
        .s_malformed(malformed),
        .s_packet_end(packet_end),
        .s_packet_bad(packet_bad),
        .s_gap(gap),
        .s_seq_error(seq_error),
        .s_fifo_overflow(fifo_overflow),
        .s_bid_valid(bid_valid),
        .s_bid_price(bid_price),
        .s_ask_valid(ask_valid),
        .s_ask_price(ask_price),
        .s_book_ready(book_ready),
        .s_settled(settled),
        .s_book_stale(book_stale_reasons),
        .m_go_toggle(go_toggle),
        .m_commit(commit),
        .m_order_price(order_price),
        .m_order_number(order_number),
        .m_order_sequence(order_sequence),
        .m_stale(stale),
        .m_feed_stale(feed_stale_reasons),
        .cnt_go(rx_counters.go),
        .cnt_commit(rx_counters.commit),
        .cnt_skipped(rx_counters.skipped),
        .cnt_rate_blocked(rx_counters.rate_blocked),
        .cnt_unsettled(rx_counters.unsettled),
        .cnt_price_blocked(rx_counters.price_blocked),
        .cnt_escaped(rx_counters.escaped),
        .cnt_total_blocked(rx_counters.total_blocked),
        .committed_shares(rx_counters.committed_shares)
    );

    order_tx order_tx (
        .*,
        .clk(tx_clk),
        .rst(tx_rst),
        .cfg_destination_mac(cfg_tx.destination_mac),
        .cfg_source_mac(cfg_tx.source_mac),
        .cfg_source_ip(cfg_tx.source_ip),
        .cfg_exchange_ip(cfg_tx.exchange_ip),
        .cfg_discard_ip(cfg_tx.discard_ip),
        .cfg_source_port(cfg_tx.source_port),
        .cfg_destination_port(cfg_tx.destination_port),
        .s_go_toggle(go_toggle),
        .s_commit(commit),
        .s_order_price(order_price),
        .s_order_number(order_number),
        .s_order_sequence(order_sequence),
        .m_exchange_toggle(exchange_toggle),
        .cnt_exchange(tx_counters.exchange),
        .cnt_discard(tx_counters.discard),
        .cnt_late_commit(tx_counters.late_commit),
        .cnt_busy(tx_counters.busy)
    );

endmodule

`default_nettype wire
