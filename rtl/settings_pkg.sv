// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Settings that the registers give to the design. They may change only while no traffic flows

`default_nettype none

package settings_pkg;

    import itch_pkg::*;

    typedef struct packed {
        logic [31:0] feed_ip;
        logic [15:0] feed_port;
        logic [15:0] stock_number;
        logic [31:0] window_base;
        logic [1:0]  start_point;
        logic [1:0]  start_delay;
        logic [31:0] minimum_shares;
        logic [31:0] maximum_order_shares;
        logic [31:0] maximum_price_step;
        logic [31:0] maximum_frames;
        logic [31:0] maximum_total_shares;
    } rx_settings_t;

    typedef struct packed {
        logic [47:0] destination_mac;
        logic [47:0] source_mac;
        logic [31:0] source_ip;
        logic [31:0] exchange_ip;
        logic [31:0] discard_ip;
        logic [15:0] source_port;
        logic [15:0] destination_port;
    } tx_settings_t;

    typedef struct packed {
        logic [31:0] match;
        logic [31:0] drop;
        logic [31:0] gap;
        logic [31:0] lost_messages;
        logic [31:0] repeated;
        logic [31:0] seq_error;
        logic [31:0] corrupted;
        logic [31:0] go;
        logic [31:0] commit;
        logic [31:0] skipped;
        logic [31:0] rate_blocked;
        logic [31:0] unsettled;
        logic [31:0] price_blocked;
        logic [31:0] escaped;
        logic [31:0] total_blocked;
        logic [31:0] committed_shares;
    } rx_counters_t;

    typedef struct packed {
        logic [31:0] exchange;
        logic [31:0] discard;
        logic [31:0] late_commit;
        logic [31:0] busy;
    } tx_counters_t;

    typedef struct packed {
        logic [31:0] bin_count;
        logic [31:0] samples;
        logic [31:0] minimum;
        logic [31:0] maximum;
        logic [31:0] overflow;
    } histogram_t;

    // Everything in the rx_clk domain that the registers can show
    typedef struct packed {
        logic         book_ready;
        logic         halted;
        logic         stale;
        logic         bid_valid;
        logic         ask_valid;
        feed_stale_t  feed_stale_reasons;
        book_stale_t  book_stale_reasons;
        logic [31:0]  bid_price;
        logic [31:0]  ask_price;
        rx_counters_t counters;
        histogram_t   histogram;
    } rx_status_t;

endpackage

`default_nettype wire
