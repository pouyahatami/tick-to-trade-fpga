// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Sends the 60-byte order frame and picks its destination address at the last moment

`default_nettype none

module order_tx (
    input  var logic        clk,
    input  var logic        rst,

    input  var logic [47:0] cfg_destination_mac,
    input  var logic [47:0] cfg_source_mac,
    input  var logic [31:0] cfg_source_ip,
    input  var logic [31:0] cfg_exchange_ip,
    input  var logic [31:0] cfg_discard_ip,
    input  var logic [15:0] cfg_source_port,
    input  var logic [15:0] cfg_destination_port,
    input  var logic [31:0] cfg_order_shares,

    // These come from the RX clock. The order fields hold still while a frame is sent
    input  var logic        s_go_toggle,
    input  var logic        s_commit,
    input  var logic [31:0] s_order_price,
    input  var logic [31:0] s_order_number,
    input  var logic [31:0] s_order_sequence,

    output var logic [63:0] m_axis_tdata,
    output var logic [7:0]  m_axis_tkeep,
    output var logic        m_axis_tvalid,
    input  var logic        m_axis_tready,
    output var logic        m_axis_tlast,
    output var logic        m_axis_tuser,

    // This changes 1 cycle after an exchange address goes on the bus, to measure the latency
    output var logic        m_exchange_toggle,

    output var logic [31:0] cnt_exchange,
    output var logic [31:0] cnt_discard,
    output var logic [31:0] cnt_late_commit,
    output var logic [31:0] cnt_busy
);

    localparam logic [2:0]  ADDRESS_WORD = 3'd3;
    localparam logic [2:0]  LAST_WORD = 3'd7;
    localparam logic [3:0]  COMMIT_GONE_CYCLES = 4'd14;
    localparam logic [15:0] IPV4_ETHERTYPE = 16'h0800;
    localparam logic [15:0] VERSION_4_LENGTH_20 = 16'h4500;
    localparam logic [15:0] IP_LENGTH = 16'd46;
    localparam logic [15:0] TIME_TO_LIVE_64_UDP = 16'h4011;
    localparam logic [15:0] UDP_LENGTH = 16'd26;

    logic             go_toggle;
    logic             go_toggle_previous;
    logic             commit;
    logic             go;
    logic             sending;
    logic             word_taken;
    logic [2:0]       word_index;
    logic [2:0]       next_word_index;
    logic             load_word;
    logic [63:0]      stored_word;
    logic [63:0]      exchange_address_word;
    logic             is_address_word;
    logic             address_chosen;
    logic             choose_address;
    logic             to_exchange;
    logic             to_exchange_now;
    logic             late_commit_possible;
    logic [3:0]       cycles_since_go;
    logic [15:0]      destination_ip_low;
    logic [15:0]      exchange_checksum;
    logic [15:0]      discard_checksum;
    logic [7:0][63:0] frame_words;

    synchronizer go_synchronizer (.*, .async_in(s_go_toggle), .sync_out(go_toggle));
    synchronizer commit_synchronizer (.*, .async_in(s_commit), .sync_out(commit));

    // Only the two addresses change in the IP header, so the rest of the sum is constant
    function automatic logic [15:0] ip_checksum(input logic [31:0] source,
                                                input logic [31:0] destination);
        logic [18:0] sum;
        logic [16:0] folded;
        sum = 19'(VERSION_4_LENGTH_20) + 19'(IP_LENGTH) + 19'(TIME_TO_LIVE_64_UDP)
              + 19'(source[31:16]) + 19'(source[15:0])
              + 19'(destination[31:16]) + 19'(destination[15:0]);
        folded = 17'(sum[15:0]) + 17'(sum[18:16]);
        return ~(folded[15:0] + 16'(folded[16]));
    endfunction

    assign go = (go_toggle != go_toggle_previous);
    // Word 0 is constant and waits on the bus, so a frame starts in the cycle that go is seen
    assign m_axis_tvalid = sending || go;
    assign word_taken = m_axis_tvalid && m_axis_tready;
    assign next_word_index = word_index + 3'(word_taken);
    assign load_word = !m_axis_tvalid || word_taken;

    // The commit is read in the first cycle of word 3. After that the choice cannot change
    assign is_address_word = (word_index == ADDRESS_WORD);
    assign choose_address = is_address_word && !address_chosen;
    assign to_exchange_now = choose_address ? commit : to_exchange;
    assign destination_ip_low = to_exchange_now ? cfg_exchange_ip[15:0] : cfg_discard_ip[15:0];

    // Written most significant byte first, as the bytes go out
    assign frame_words[0] = {cfg_destination_mac, cfg_source_mac[47:32]};
    assign frame_words[1] = {cfg_source_mac[31:0], IPV4_ETHERTYPE, VERSION_4_LENGTH_20};
    assign frame_words[2] = {IP_LENGTH, 32'd0, TIME_TO_LIVE_64_UDP};
    assign frame_words[3] = {discard_checksum, cfg_source_ip, cfg_discard_ip[31:16]};
    assign frame_words[4] = {destination_ip_low, cfg_source_port, cfg_destination_port,
                             UDP_LENGTH};
    assign frame_words[5] = {16'd0, "O", "B", s_order_price};
    assign frame_words[6] = {cfg_order_shares, s_order_number};
    assign frame_words[7] = {s_order_sequence, 32'd0};

    assign exchange_address_word = {exchange_checksum, cfg_source_ip, cfg_exchange_ip[31:16]};
    assign m_axis_tdata = (is_address_word && to_exchange_now) ? {<<8{exchange_address_word}}
                                                               : stored_word;

    always_ff @(posedge clk) begin
        exchange_checksum <= ip_checksum(cfg_source_ip, cfg_exchange_ip);
        discard_checksum <= ip_checksum(cfg_source_ip, cfg_discard_ip);
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            go_toggle_previous <= 1'b0;
            sending <= 1'b0;
            word_index <= 3'd0;
            address_chosen <= 1'b0;
            to_exchange <= 1'b0;
            m_exchange_toggle <= 1'b0;
            cycles_since_go <= COMMIT_GONE_CYCLES;
        end else begin
            go_toggle_previous <= go_toggle;
            if (go) begin
                cycles_since_go <= 4'd0;
            end else if (cycles_since_go != COMMIT_GONE_CYCLES) begin
                cycles_since_go <= cycles_since_go + 4'd1;
            end
            sending <= m_axis_tvalid && !(word_taken && (word_index == LAST_WORD));
            word_index <= next_word_index;
            address_chosen <= is_address_word && !word_taken;
            if (choose_address) begin
                to_exchange <= commit;
                m_exchange_toggle <= m_exchange_toggle ^ commit;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (load_word) begin
            stored_word <= {<<8{frame_words[next_word_index]}};
            m_axis_tkeep <= (next_word_index == LAST_WORD) ? 8'h0F : 8'hFF;
            m_axis_tlast <= (next_word_index == LAST_WORD);
        end
    end

    assign m_axis_tuser = 1'b0;

    // A commit seen after the discard address was picked came too late, until it must be gone
    always_ff @(posedge clk) begin
        if (rst) begin
            late_commit_possible <= 1'b0;
            cnt_exchange <= 32'd0;
            cnt_discard <= 32'd0;
            cnt_late_commit <= 32'd0;
            cnt_busy <= 32'd0;
        end else begin
            if (choose_address) begin
                late_commit_possible <= !commit;
                cnt_exchange <= cnt_exchange + 32'(commit);
                cnt_discard <= cnt_discard + 32'(!commit);
            end else if (commit || (cycles_since_go == COMMIT_GONE_CYCLES)) begin
                late_commit_possible <= 1'b0;
            end
            cnt_late_commit <= cnt_late_commit + 32'(late_commit_possible && commit);
            cnt_busy <= cnt_busy + 32'(go && sending);
        end
    end

endmodule

`default_nettype wire
