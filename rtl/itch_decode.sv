// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Reads the fields of each ITCH message for one stock and turns it into a book operation

`default_nettype none

module itch_decode
    import itch_pkg::*;
(
    input  var logic             clk,
    input  var logic             rst,

    input  var logic [15:0]      cfg_stock_number,

    // The design does not use the time, stock name and firm name in these bytes
    /* verilator lint_off UNUSEDSIGNAL */
    input  var logic [39:0][7:0] s_message,
    /* verilator lint_on UNUSEDSIGNAL */
    input  var logic             s_message_valid,
    input  var logic             s_message_done,
    input  var logic [5:0]       s_bytes_arrived,
    input  var logic [15:0]      s_message_length,
    input  var logic [63:0]      s_message_sequence,

    input  var logic             s_packet_end,

    // Everything but m_halted belongs to the message bytes on the input now
    output var logic             m_add_known,
    output var logic             m_shares_known,
    output var logic             m_operation_valid,
    output var operation_kind_t  m_kind,
    output var logic [63:0]      m_reference,
    output var logic [63:0]      m_new_reference,
    output var logic             m_is_buy,
    output var logic [31:0]      m_shares,
    output var logic [31:0]      m_price,
    output var logic [63:0]      m_message_sequence,

    output var logic             m_halted,
    output var logic             m_wrong_length
);

    // How many bytes must have arrived before a field can be used
    localparam logic [5:0] STOCK_BYTES = 6'd3;
    localparam logic [5:0] ADD_SHARES_BYTES = 6'd24;
    localparam logic [5:0] TRADING_STATE_BYTES = 6'd20;
    localparam logic [5:0] OPERATIONAL_HALT_BYTES = 6'd21;

    logic [5:0]      earlier_bytes;
    logic            is_for_stock;
    logic            is_used_type;
    logic            is_operation;
    logic            is_trading_action;
    logic            is_operational_halt;
    logic            trading_halted;
    logic            operational_halted;
    logic            is_accepted;
    operation_kind_t kind;
    logic [15:0]     required_length;
    logic [5:0]      operation_bytes;

    assign is_for_stock = (s_bytes_arrived >= STOCK_BYTES)
                          && ({s_message[1], s_message[2]} == cfg_stock_number);

    always_comb begin
        is_used_type = 1'b1;
        is_operation = 1'b1;
        is_trading_action = 1'b0;
        is_operational_halt = 1'b0;
        kind = ADD;
        required_length = 16'd0;
        operation_bytes = 6'd0;
        case (s_message[0])
            "A": begin kind = ADD;     required_length = 16'd36; operation_bytes = 6'd36; end
            "F": begin kind = ADD;     required_length = 16'd40; operation_bytes = 6'd36; end
            "E": begin kind = REDUCE;  required_length = 16'd31; operation_bytes = 6'd23; end
            "C": begin kind = REDUCE;  required_length = 16'd36; operation_bytes = 6'd23; end
            "X": begin kind = REDUCE;  required_length = 16'd23; operation_bytes = 6'd23; end
            "D": begin kind = DELETE;  required_length = 16'd19; operation_bytes = 6'd19; end
            "U": begin kind = REPLACE; required_length = 16'd35; operation_bytes = 6'd35; end
            "H": begin
                is_operation = 1'b0;
                is_trading_action = 1'b1;
                required_length = 16'd25;
            end
            "h": begin
                is_operation = 1'b0;
                is_operational_halt = 1'b1;
                required_length = 16'd21;
            end
            default: begin
                is_used_type = 1'b0;
                is_operation = 1'b0;
            end
        endcase
    end

    assign is_accepted = s_message_valid && is_for_stock && is_used_type
                         && (s_message_length == required_length);

    // A field is new in the word that takes the byte count past the end of the field
    function automatic logic just_arrived(input logic [5:0] field_end, input logic [5:0] earlier,
                                          input logic [5:0] arrived);
        return (earlier < field_end) && (arrived >= field_end);
    endfunction

    always_ff @(posedge clk) begin
        if (rst) begin
            earlier_bytes <= 6'd0;
        end else if (s_message_done || s_packet_end) begin
            earlier_bytes <= 6'd0;
        end else if (s_message_valid) begin
            earlier_bytes <= s_bytes_arrived;
        end
    end

    always_comb begin
        m_add_known = is_accepted && is_operation && (kind == ADD)
                      && just_arrived(STOCK_BYTES, earlier_bytes, s_bytes_arrived);
        m_shares_known = is_accepted && is_operation && (kind == ADD)
                         && just_arrived(ADD_SHARES_BYTES, earlier_bytes, s_bytes_arrived);
        m_operation_valid = is_accepted && is_operation
                            && just_arrived(operation_bytes, earlier_bytes, s_bytes_arrived);
        m_wrong_length = s_message_valid && is_for_stock && is_used_type
                         && (s_message_length != required_length)
                         && just_arrived(STOCK_BYTES, earlier_bytes, s_bytes_arrived);
    end

    // Numbers arrive most significant byte first
    always_comb begin
        m_kind = kind;
        m_reference = {<<8{s_message[18:11]}};
        m_new_reference = {<<8{s_message[26:19]}};
        m_is_buy = (s_message[19] == "B");
        m_message_sequence = s_message_sequence;
        case (kind)
            REDUCE:  m_shares = {<<8{s_message[22:19]}};
            REPLACE: m_shares = {<<8{s_message[30:27]}};
            default: m_shares = {<<8{s_message[23:20]}};
        endcase
        m_price = (kind == REPLACE) ? {<<8{s_message[34:31]}} : {<<8{s_message[35:32]}};
    end

    // A replay can start after the message that opened trading, so reset means not halted
    always_ff @(posedge clk) begin
        if (rst) begin
            trading_halted <= 1'b0;
        end else if (is_accepted && is_trading_action
                     && (s_bytes_arrived >= TRADING_STATE_BYTES)) begin
            trading_halted <= (s_message[19] != "T");
        end
    end

    // This halt is separate from the trading state. NASDAQ also reports it for its other markets
    always_ff @(posedge clk) begin
        if (rst) begin
            operational_halted <= 1'b0;
        end else if (is_accepted && is_operational_halt
                     && (s_bytes_arrived >= OPERATIONAL_HALT_BYTES)
                     && (s_message[19] == "Q")) begin
            operational_halted <= (s_message[20] != "T");
        end
    end

    assign m_halted = trading_halted || operational_halted;

endmodule

`default_nettype wire
