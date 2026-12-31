// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Keeps every live order of one stock and the total shares at each price, and finds the best prices

module order_book
    import itch_pkg::*;
(
    input  logic        clk,
    input  logic        rst,

    // Price of the lowest slot in the book, in units of $0.0001. It must be a whole cent
    input  logic [31:0] cfg_window_base,

    input  logic        s_operation_valid,
    output logic        s_operation_ready,
    input  operation_t  s_operation,

    // Best buy price (highest) and best sell price (lowest). Valid is 0 when that side is empty
    output logic        m_bid_valid,
    output logic [31:0] m_bid_price,
    output logic        m_ask_valid,
    output logic [31:0] m_ask_price,

    output logic        m_book_ready,
    output logic        m_settled,
    output book_stale_t m_stale_reasons
);

    localparam int ROW_BITS = 11;
    localparam int LEVEL_BITS = 12;
    localparam int TABLE_SLOTS = 4;
    localparam int OVERFLOW_SLOTS = 16;
    localparam int ALL_SLOTS = TABLE_SLOTS + OVERFLOW_SLOTS;
    localparam int LAST_STAGE = 8;

    // Prices count in $0.0001, so a level of one cent is 100
    localparam logic [31:0] WINDOW_SIZE = 32'd409600;
    localparam logic [11:0] EDGE_LEVELS = 12'd64;

    // A divider is slow, so divide by 25 with a multiply and a shift. Exact for every slot
    localparam logic [17:0] DIVIDE_BY_25_FACTOR = 18'd167773;
    localparam int          DIVIDE_BY_25_SHIFT = 22;

    typedef struct packed {
        logic                  valid;
        logic [63:0]           reference;
        logic                  is_buy;
        logic [31:0]           shares;
        logic                  has_level;
        logic [LEVEL_BITS-1:0] level;
    } order_t;

    // Hash an order reference to the row of the order table that holds it, so no search is needed
    function automatic logic [ROW_BITS-1:0] reference_to_row(
        input logic [63:0] order_reference,
        input int          piece_spacing
    );
        logic [ROW_BITS-1:0] row_number;
        row_number = '0;
        for (int piece_start = 0; piece_start < 64; piece_start += piece_spacing) begin
            row_number ^= ROW_BITS'(order_reference >> piece_start);
        end
        return row_number;
    endfunction

    function automatic logic [5:0] highest_set_bit(input logic [63:0] bits);
        logic [5:0] position;
        position = 6'd0;
        for (int index = 0; index < 64; index++) begin
            if (bits[index]) position = 6'(index);
        end
        return position;
    endfunction

    // Bit n says that stage n holds a change to the book
    logic [LAST_STAGE:1]   stage_valid;

    logic                  clearing;
    logic [LEVEL_BITS-1:0] clear_address;

    // Stage 0: pick the next change and read its two rows of the order table
    logic                  wait_cycle;
    logic                  second_half;
    logic                  start_change;
    logic                  start_is_add;
    logic [63:0]           start_reference;
    logic [1:0][ROW_BITS-1:0] start_rows;
    logic [31:0]           start_price_offset;
    logic                  start_below_window;
    logic                  start_above_window;

    // Stage 1: compare references, and pick a free place for an add
    logic                  s1_is_add;
    logic                  s1_remove_all;
    logic [63:0]           s1_reference;
    logic                  s1_is_buy;
    logic [31:0]           s1_shares;
    logic [1:0][ROW_BITS-1:0] s1_rows;
    logic [18:0]           s1_price_offset;
    logic                  s1_below_window;
    logic                  s1_above_window;
    logic [LEVEL_BITS-1:0] s1_level;
    order_t                s1_table_orders [TABLE_SLOTS];
    order_t                s1_orders [ALL_SLOTS];
    logic [ALL_SLOTS-1:0]  s1_matches;
    order_t                s1_found_order;
    logic [1:0][1:0]       s1_fills;
    logic                  s1_bank;
    logic                  s1_use_overflow;
    logic [OVERFLOW_SLOTS-1:0] s1_overflow_free;
    logic [OVERFLOW_SLOTS-1:0] s1_first_free;
    logic [ALL_SLOTS-1:0]  s1_free_slot;

    // Stage 2: work out the changed order and write it back
    logic                  s2_is_add;
    logic                  s2_remove_all;
    logic [63:0]           s2_reference;
    logic                  s2_is_buy;
    logic [31:0]           s2_shares;
    logic [1:0][ROW_BITS-1:0] s2_rows;
    logic [16:0]           s2_price_offset;
    logic                  s2_price_is_rounded;
    logic                  s2_below_window;
    logic                  s2_above_window;
    logic [LEVEL_BITS-1:0] s2_level;
    logic                  s2_has_level;
    logic                  s2_found;
    logic [ALL_SLOTS-1:0]  s2_slot;
    order_t                s2_found_order;
    logic                  s2_fills_overflow;
    logic                  s2_too_many_shares;
    logic [31:0]           s2_removed_shares;
    logic                  s2_change_is_good;
    order_t                s2_new_order;
    logic [ALL_SLOTS-1:0]  s2_write;

    // The write of stage 2 happens on the edge where the next change reads, so it is passed on
    logic [TABLE_SLOTS-1:0] bypass;
    order_t                bypass_order;
    order_t                table_read_data [TABLE_SLOTS];
    order_t                overflow_orders [OVERFLOW_SLOTS];

    // Stages 3 and 4: change the total shares at the price. A sell level is stored inverted, so
    // the best price of both sides is the highest one with shares
    logic                  s3_is_buy;
    logic                  s3_is_add;
    logic [LEVEL_BITS-1:0] s3_level;
    logic [31:0]           s3_shares;
    logic                  s3_has_level;
    logic                  s4_is_buy;
    logic                  s4_is_add;
    logic [LEVEL_BITS-1:0] s4_level;
    logic [31:0]           s4_shares;
    logic                  s4_has_level;
    logic [1:0][31:0]      level_read_data;
    logic [31:0]           s4_new_total;

    // Stage 5: update the word of 64 bits that says which nearby levels have shares
    logic                  s5_is_buy;
    logic [LEVEL_BITS-1:0] s5_level;
    logic                  s5_has_level;
    logic                  s5_is_empty;
    logic [63:0]           level_used [128];
    logic                  level_used_write;
    logic [6:0]            level_used_address;
    logic [63:0]           level_used_data;
    logic [63:0]           s5_old_word;
    logic [63:0]           s5_level_mask;
    logic [63:0]           s5_new_word;

    // Stage 6: update the bits that say which words are not 0, and find the next best word
    logic                  s6_is_buy;
    logic [LEVEL_BITS-1:0] s6_level;
    logic                  s6_has_level;
    logic                  s6_is_empty;
    logic [63:0]           s6_word;
    logic                  s6_word_used;
    logic [1:0][63:0]      word_used;
    logic [63:0]           s6_word_mask;
    logic [63:0]           s6_new_word_used;

    // Stage 7: update the best level
    logic                  s7_is_buy;
    logic [LEVEL_BITS-1:0] s7_level;
    logic                  s7_has_level;
    logic                  s7_is_empty;
    logic                  s7_same_word;
    logic [63:0]           s7_word;
    logic                  s7_any_used;
    logic [5:0]            s7_next_word_number;
    logic [LEVEL_BITS-1:0] s7_next_level;
    logic [1:0]            best_valid;
    logic [1:0][LEVEL_BITS-1:0] best_level;

    // Stage 8: turn the best levels into prices and check their distance from the edge
    logic [LEVEL_BITS-1:0] ask_level;
    logic [1:0]            near_edge;

    // One operation takes one change, or two for a replace, and a change starts every 2 cycles
    assign start_change = s_operation_valid && !wait_cycle && !clearing;
    assign s_operation_ready = start_change && ((s_operation.kind != REPLACE) || second_half);
    assign start_is_add = (s_operation.kind == ADD) || second_half;
    assign start_reference = second_half ? s_operation.new_reference : s_operation.reference;
    // Two spacings give two different rows, so orders that share one row rarely share the other
    assign start_rows[0] = reference_to_row(start_reference, ROW_BITS);
    assign start_rows[1] = reference_to_row(start_reference, ROW_BITS + 2);
    assign start_price_offset = s_operation.price - cfg_window_base;
    assign start_below_window = (s_operation.price < cfg_window_base);
    assign start_above_window = !start_below_window && (start_price_offset >= WINDOW_SIZE);

    always_ff @(posedge clk) begin
        if (rst) begin
            clearing <= 1'b1;
            clear_address <= '0;
            m_book_ready <= 1'b0;
        end else if (clearing) begin
            clearing <= (clear_address != '1);
            clear_address <= clear_address + LEVEL_BITS'(1);
            m_book_ready <= (clear_address == '1);
        end
    end

    // The add of a replace needs the side of the old order. It is dropped if that order is unknown
    always_ff @(posedge clk) begin
        if (rst) begin
            wait_cycle <= 1'b0;
            second_half <= 1'b0;
            stage_valid <= '0;
        end else begin
            wait_cycle <= start_change;
            if (start_change) begin
                second_half <= (s_operation.kind == REPLACE) && !second_half;
            end
            stage_valid <= {stage_valid[LAST_STAGE-1:1],
                            start_change && (!second_half || s2_found)};
        end
    end

    always_ff @(posedge clk) begin
        s1_is_add <= start_is_add;
        s1_remove_all <= (s_operation.kind != REDUCE);
        s1_reference <= start_reference;
        s1_is_buy <= second_half ? s2_found_order.is_buy : s_operation.is_buy;
        s1_shares <= s_operation.shares;
        s1_rows <= start_rows;
        s1_price_offset <= start_price_offset[18:0];
        s1_below_window <= start_below_window;
        s1_above_window <= start_above_window;
    end

    for (genvar slot = 0; slot < TABLE_SLOTS; slot++) begin : gen_order_table
        simple_dual_port_ram #(
            .ADDRESS_BITS(ROW_BITS),
            .DATA_BITS($bits(order_t))
        ) order_ram (
            .*,
            .write_enable(clearing || s2_write[slot]),
            .write_address(clearing ? clear_address[ROW_BITS-1:0] : s2_rows[slot / 2]),
            .write_data(clearing ? '0 : s2_new_order),
            .read_address(start_rows[slot / 2]),
            .read_data(table_read_data[slot])
        );

        always_ff @(posedge clk) begin
            bypass[slot] <= s2_write[slot] && (s2_rows[slot / 2] == start_rows[slot / 2]);
        end

        assign s1_table_orders[slot] = bypass[slot] ? bypass_order : table_read_data[slot];
    end

    always_ff @(posedge clk) begin
        bypass_order <= s2_new_order;
    end

    always_comb begin
        for (int slot = 0; slot < ALL_SLOTS; slot++) begin
            s1_orders[slot] = (slot < TABLE_SLOTS)
                              ? s1_table_orders[slot % TABLE_SLOTS]
                              : overflow_orders[(slot - TABLE_SLOTS) % OVERFLOW_SLOTS];
        end
    end

    always_comb begin
        s1_found_order = '0;
        for (int slot = 0; slot < ALL_SLOTS; slot++) begin
            s1_matches[slot] = s1_orders[slot].valid
                               && (s1_orders[slot].reference == s1_reference);
            if (s1_matches[slot]) s1_found_order |= s1_orders[slot];
        end
    end

    // An add goes to the bank whose row is emptier, or to the overflow if both rows are full
    always_comb begin
        for (int bank = 0; bank < 2; bank++) begin
            s1_fills[bank] = 2'(s1_orders[2 * bank].valid) + 2'(s1_orders[2 * bank + 1].valid);
        end
        for (int slot = 0; slot < OVERFLOW_SLOTS; slot++) begin
            s1_overflow_free[slot] = !overflow_orders[slot].valid;
        end
    end

    assign s1_bank = (s1_fills[1] < s1_fills[0]);
    assign s1_use_overflow = (s1_fills[s1_bank] == 2'd2);
    assign s1_first_free = s1_overflow_free & (~s1_overflow_free + OVERFLOW_SLOTS'(1));

    always_comb begin
        s1_free_slot = '0;
        if (s1_use_overflow) begin
            s1_free_slot[ALL_SLOTS-1:TABLE_SLOTS] = s1_first_free;
        end else begin
            s1_free_slot[{3'b0, s1_bank, 1'b0}] = !s1_orders[{3'b0, s1_bank, 1'b0}].valid;
            s1_free_slot[{3'b0, s1_bank, 1'b1}] = s1_orders[{3'b0, s1_bank, 1'b0}].valid;
        end
    end

    // A whole cent is divisible by 4 and by 25. The low 2 bits show the first
    assign s1_level = LEVEL_BITS'((35'(s1_price_offset[18:2]) * 35'(DIVIDE_BY_25_FACTOR))
                                  >> DIVIDE_BY_25_SHIFT);

    always_ff @(posedge clk) begin
        s2_is_add <= s1_is_add;
        s2_remove_all <= s1_remove_all;
        s2_reference <= s1_reference;
        s2_is_buy <= s1_is_buy;
        s2_shares <= s1_shares;
        s2_rows <= s1_rows;
        s2_price_offset <= s1_price_offset[18:2];
        s2_price_is_rounded <= (s1_price_offset[1:0] != 2'd0);
        s2_below_window <= s1_below_window;
        s2_above_window <= s1_above_window;
        s2_level <= s1_level;
        s2_found <= stage_valid[1] && (s1_matches != '0);
        s2_slot <= s1_is_add ? s1_free_slot : s1_matches;
        s2_found_order <= s1_found_order;
        s2_fills_overflow <= s1_use_overflow && ((s1_overflow_free & ~s1_first_free) == '0);
    end

    assign s2_has_level = !s2_below_window && !s2_above_window && !s2_price_is_rounded
                          && (17'(s2_level) * 17'd25 == s2_price_offset);
    assign s2_too_many_shares = !s2_remove_all && (s2_shares > s2_found_order.shares);
    assign s2_removed_shares = (s2_remove_all || s2_too_many_shares) ? s2_found_order.shares
                                                                     : s2_shares;
    assign s2_change_is_good = stage_valid[2] && (s2_is_add != s2_found);
    assign s2_write = s2_change_is_good ? s2_slot : '0;

    always_comb begin
        s2_new_order = s2_found_order;
        if (s2_is_add) begin
            s2_new_order.valid = 1'b1;
            s2_new_order.reference = s2_reference;
            s2_new_order.is_buy = s2_is_buy;
            s2_new_order.shares = s2_shares;
            s2_new_order.has_level = s2_has_level;
            s2_new_order.level = s2_level;
        end else begin
            s2_new_order.valid = (s2_removed_shares != s2_found_order.shares);
            s2_new_order.shares = s2_found_order.shares - s2_removed_shares;
        end
    end

    always_ff @(posedge clk) begin
        for (int slot = 0; slot < OVERFLOW_SLOTS; slot++) begin
            if (rst) begin
                overflow_orders[slot].valid <= 1'b0;
            end else if (s2_write[TABLE_SLOTS + slot]) begin
                overflow_orders[slot] <= s2_new_order;
            end
        end
    end

    // A change from before a reset must not set a price after it
    always_ff @(posedge clk) begin
        if (rst) begin
            s3_has_level <= 1'b0;
            s4_has_level <= 1'b0;
            s5_has_level <= 1'b0;
            s6_has_level <= 1'b0;
            s7_has_level <= 1'b0;
        end else begin
            s3_has_level <= s2_change_is_good && s2_new_order.has_level;
            s4_has_level <= s3_has_level;
            s5_has_level <= s4_has_level;
            s6_has_level <= s5_has_level;
            s7_has_level <= s6_has_level;
        end
    end

    always_ff @(posedge clk) begin
        s3_is_buy <= s2_new_order.is_buy;
        s3_is_add <= s2_is_add;
        s3_level <= s2_new_order.is_buy ? s2_new_order.level : ~s2_new_order.level;
        s3_shares <= s2_is_add ? s2_shares : s2_removed_shares;

        s4_is_buy <= s3_is_buy;
        s4_is_add <= s3_is_add;
        s4_level <= s3_level;
        s4_shares <= s3_shares;
    end

    // The next change reads one cycle after this one writes, so the totals need no bypass
    for (genvar side = 0; side < 2; side++) begin : gen_level_table
        simple_dual_port_ram #(
            .ADDRESS_BITS(LEVEL_BITS),
            .DATA_BITS(32)
        ) level_ram (
            .*,
            .write_enable(clearing || (s4_has_level && (s4_is_buy == 1'(side)))),
            .write_address(clearing ? clear_address : s4_level),
            .write_data(clearing ? 32'd0 : s4_new_total),
            .read_address(s3_level),
            .read_data(level_read_data[side])
        );
    end

    assign s4_new_total = s4_is_add ? level_read_data[s4_is_buy] + s4_shares
                                    : level_read_data[s4_is_buy] - s4_shares;

    always_ff @(posedge clk) begin
        s5_is_buy <= s4_is_buy;
        s5_level <= s4_level;
        s5_is_empty <= (s4_new_total == 32'd0);
    end

    assign s5_old_word = level_used[{s5_is_buy, s5_level[11:6]}];
    assign s5_level_mask = 64'd1 << s5_level[5:0];
    assign s5_new_word = s5_is_empty ? (s5_old_word & ~s5_level_mask)
                                     : (s5_old_word | s5_level_mask);

    assign level_used_write = clearing || s5_has_level;
    assign level_used_address = clearing ? clear_address[6:0] : {s5_is_buy, s5_level[11:6]};
    assign level_used_data = clearing ? 64'd0 : s5_new_word;

    always_ff @(posedge clk) begin
        if (level_used_write) begin
            level_used[level_used_address] <= level_used_data;
        end
    end

    always_ff @(posedge clk) begin
        s6_is_buy <= s5_is_buy;
        s6_level <= s5_level;
        s6_is_empty <= s5_is_empty;
        s6_word <= s5_new_word;
    end

    assign s6_word_used = (s6_word != '0);

    assign s6_word_mask = 64'd1 << s6_level[11:6];
    assign s6_new_word_used = s6_word_used ? (word_used[s6_is_buy] | s6_word_mask)
                                           : (word_used[s6_is_buy] & ~s6_word_mask);

    always_ff @(posedge clk) begin
        if (rst) begin
            word_used <= '0;
        end else if (s6_has_level) begin
            word_used[s6_is_buy] <= s6_new_word_used;
        end
    end

    always_ff @(posedge clk) begin
        s7_is_buy <= s6_is_buy;
        s7_level <= s6_level;
        s7_is_empty <= s6_is_empty;
        s7_same_word <= s6_word_used;
        s7_word <= s6_word;
        s7_any_used <= (s6_new_word_used != '0);
        s7_next_word_number <= s6_word_used ? s6_level[11:6] : highest_set_bit(s6_new_word_used);
    end

    assign s7_next_level = {s7_next_word_number,
                            highest_set_bit(s7_same_word
                                            ? s7_word
                                            : level_used[{s7_is_buy, s7_next_word_number}])};

    always_ff @(posedge clk) begin
        if (rst) begin
            best_valid <= 2'b00;
        end else if (s7_has_level) begin
            if (!s7_is_empty) begin
                best_valid[s7_is_buy] <= 1'b1;
                if (!best_valid[s7_is_buy] || (s7_level > best_level[s7_is_buy])) begin
                    best_level[s7_is_buy] <= s7_level;
                end
            end else if (s7_level == best_level[s7_is_buy]) begin
                best_valid[s7_is_buy] <= s7_any_used;
                best_level[s7_is_buy] <= s7_next_level;
            end
        end
    end

    assign ask_level = ~best_level[0];

    always_comb begin
        for (int side = 0; side < 2; side++) begin
            near_edge[side] = best_valid[side] && ((best_level[side] < EDGE_LEVELS)
                                                   || (~best_level[side] < EDGE_LEVELS));
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            m_bid_valid <= 1'b0;
            m_ask_valid <= 1'b0;
        end else begin
            m_bid_valid <= best_valid[1];
            m_ask_valid <= best_valid[0];
        end
        m_bid_price <= cfg_window_base + 32'(best_level[1]) * 32'd100;
        m_ask_price <= cfg_window_base + 32'(ask_level) * 32'd100;
    end

    // The stages cover the price registers too, so settled means that the outputs are final
    assign m_settled = m_book_ready && !s_operation_valid && (stage_valid == '0);

    always_ff @(posedge clk) begin
        if (rst) begin
            m_stale_reasons <= '0;
        end else begin
            if (stage_valid[2]) begin
                if (s2_is_add && s2_found) begin
                    m_stale_reasons.reused_reference <= 1'b1;
                end
                if (s2_is_add && !s2_found && s2_fills_overflow) begin
                    m_stale_reasons.order_table_full <= 1'b1;
                end
                if (s2_is_add && !s2_found
                    && (s2_is_buy ? s2_above_window : s2_below_window)) begin
                    m_stale_reasons.outside_window <= 1'b1;
                end
                if (!s2_is_add && !s2_found) begin
                    m_stale_reasons.unknown_order <= 1'b1;
                end
                if (!s2_is_add && s2_found && s2_too_many_shares) begin
                    m_stale_reasons.too_many_shares <= 1'b1;
                end
            end
            if (near_edge != 2'b00) begin
                m_stale_reasons.near_window_edge <= 1'b1;
            end
        end
    end

endmodule
