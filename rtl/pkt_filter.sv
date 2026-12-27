// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Marks each packet as market data or not by checking its Ethernet, IPv4 and UDP headers

`default_nettype none

module pkt_filter (
    input  var logic        clk,
    input  var logic        rst,

    input  var logic [63:0] s_axis_tdata,
    input  var logic [7:0]  s_axis_tkeep,
    input  var logic        s_axis_tvalid,
    input  var logic        s_axis_tlast,
    input  var logic        s_axis_tuser,

    input  var logic [31:0] cfg_dst_ip,
    input  var logic [15:0] cfg_dst_port,

    output var logic [63:0] m_axis_tdata,
    output var logic [7:0]  m_axis_tkeep,
    output var logic        m_axis_tvalid,
    output var logic        m_axis_tlast,
    output var logic        m_axis_tuser,

    output var logic        m_match_valid,
    output var logic        m_match,
    output var logic        m_has_vlan_tag,

    output var logic [31:0] cnt_match,
    output var logic [31:0] cnt_drop
);

    // The first byte to arrive is in the low bits, so 0x0800 on the network reads as 16'h0008
    localparam logic [15:0] VLAN_MARKER_ON_BUS = 16'h0081;
    localparam logic [15:0] IPV4_ETHERTYPE_ON_BUS = 16'h0008;
    localparam logic [7:0]  VERSION_4_LENGTH_20 = 8'h45;
    localparam logic [7:0]  UDP_PROTOCOL = 8'd17;

    // The port is in word 4, or word 5 with a VLAN tag. The word counter stops at 6
    localparam logic [2:0] UNTAGGED_PORT_WORD = 3'd4;
    localparam logic [2:0] TAGGED_PORT_WORD = 3'd5;
    localparam logic [2:0] PAST_HEADERS_WORD = 3'd6;

    logic [2:0]  word_index;
    logic        earlier_words_pass;

    logic [31:0] dst_ip_on_bus;
    logic [15:0] dst_port_on_bus;
    logic        has_vlan_tag;
    logic        this_word_passes;
    logic        passed_so_far;
    logic [2:0]  port_word;
    logic        port_reached;
    logic        check_done;
    logic        check_passed;
    logic        update_counters;

    // Swap the feed address and port into bus byte order, so they compare directly with tdata
    assign dst_ip_on_bus = {cfg_dst_ip[7:0], cfg_dst_ip[15:8], cfg_dst_ip[23:16], cfg_dst_ip[31:24]};
    assign dst_port_on_bus = {cfg_dst_port[7:0], cfg_dst_port[15:8]};

   // The VLAN marker is always at bytes 12 and 13 so we only need to check word one 
    always_comb begin
        if (word_index == 3'd0) begin
            has_vlan_tag = 1'b0;
        end else if (word_index == 3'd1) begin
            has_vlan_tag = s_axis_tkeep[5] && (s_axis_tdata[47:32] == VLAN_MARKER_ON_BUS);
        end else begin
            has_vlan_tag = m_has_vlan_tag;
        end
    end

    // Check the header fields in the current word
    always_comb begin
        case ({has_vlan_tag, word_index})
            {1'b0, 3'd1}: this_word_passes = (s_axis_tdata[47:32] == IPV4_ETHERTYPE_ON_BUS) && (s_axis_tdata[55:48] == VERSION_4_LENGTH_20);
            // The top 2 bits of the fragment field do not mark a fragment
            {1'b0, 3'd2}: this_word_passes = (s_axis_tdata[37:32] == 6'd0) && (s_axis_tdata[47:40] == 8'd0) && (s_axis_tdata[63:56] == UDP_PROTOCOL);
            {1'b0, 3'd3}: this_word_passes = (s_axis_tdata[63:48] == dst_ip_on_bus[15:0]);
            {1'b0, 3'd4}: this_word_passes = s_axis_tkeep[5] && (s_axis_tdata[15:0] == dst_ip_on_bus[31:16]) && (s_axis_tdata[47:32] == dst_port_on_bus);
            {1'b1, 3'd2}: this_word_passes = (s_axis_tdata[15:0] == IPV4_ETHERTYPE_ON_BUS) && (s_axis_tdata[23:16] == VERSION_4_LENGTH_20);
            {1'b1, 3'd3}: this_word_passes = (s_axis_tdata[5:0] == 6'd0) && (s_axis_tdata[15:8] == 8'd0) && (s_axis_tdata[31:24] == UDP_PROTOCOL);
            {1'b1, 3'd4}: this_word_passes = (s_axis_tdata[47:16] == dst_ip_on_bus);
            {1'b1, 3'd5}: this_word_passes = s_axis_tkeep[1] && (s_axis_tdata[15:0] == dst_port_on_bus);
            default:      this_word_passes = 1'b1;
        endcase
    end
    
    // The first word only contains MAC addresses and the filter lets it pass regardless of what it is  
    assign passed_so_far = this_word_passes && ((word_index == 3'd0) || earlier_words_pass);
    assign port_word = has_vlan_tag ? TAGGED_PORT_WORD : UNTAGGED_PORT_WORD;
    assign port_reached = (word_index >= port_word);
    assign check_done = port_reached || s_axis_tlast;
    assign check_passed = port_reached && passed_so_far;
    // Each packet is counted once, on its port word or on its last word if it ends earlier
    assign update_counters = (word_index == port_word) || (s_axis_tlast && !port_reached);

    always_ff @(posedge clk) begin
        m_axis_tdata <= s_axis_tdata;
        m_axis_tkeep <= s_axis_tkeep;
        m_axis_tlast <= s_axis_tlast;
        m_axis_tuser <= s_axis_tuser;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            m_axis_tvalid <= 1'b0;
        end else begin
            m_axis_tvalid <= s_axis_tvalid;
        end
    end

    // Hold everything while tvalid is low, because the packet may continue after the gap
    always_ff @(posedge clk) begin
        if (rst) begin
            word_index <= 3'd0;
        end else if (s_axis_tvalid) begin
            if (s_axis_tlast) begin
                word_index <= 3'd0;
            end else if (word_index != PAST_HEADERS_WORD) begin
                word_index <= word_index + 3'd1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            earlier_words_pass <= 1'b0;
            m_match_valid <= 1'b0;
            m_match <= 1'b0;
            m_has_vlan_tag <= 1'b0;
        end else if (s_axis_tvalid) begin
            earlier_words_pass <= passed_so_far;
            m_match_valid <= check_done;
            m_match <= check_passed;
            m_has_vlan_tag <= has_vlan_tag;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            cnt_match <= 32'd0;
            cnt_drop <= 32'd0;
        end else if (s_axis_tvalid && update_counters) begin
            if (check_passed) begin
                cnt_match <= cnt_match + 32'd1;
            end else begin
                cnt_drop <= cnt_drop + 32'd1;
            end
        end
    end

endmodule

`default_nettype wire
