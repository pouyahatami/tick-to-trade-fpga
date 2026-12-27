// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Types shared by the blocks that handle ITCH messages and book operations

`default_nettype none

package itch_pkg;

    typedef enum logic [1:0] {
        ADD     = 2'd0,
        REDUCE  = 2'd1,
        DELETE  = 2'd2,
        REPLACE = 2'd3
    } operation_kind_t;

    // Fields that a kind does not use can hold anything
    typedef struct packed {
        operation_kind_t kind;
        logic [63:0]     reference;
        logic [63:0]     new_reference;
        logic            is_buy;
        logic [31:0]     shares;
        logic [31:0]     price;
    } operation_t;

    // Why the book marked itself stale
    typedef struct packed {
        logic outside_window;
        logic near_window_edge;
        logic order_table_full;
        logic reused_reference;
        logic too_many_shares;
        logic unknown_order;
    } book_stale_t;

    // Why trigger marked the book stale: a problem with the packets, or prices that cannot be right
    typedef struct packed {
        logic crossed_book;
        logic queue_overflow;
        logic wrong_length;
        logic malformed_packet;
        logic bad_packet;
        logic sequence_error;
        logic sequence_gap;
    } feed_stale_t;

endpackage

`default_nettype wire
