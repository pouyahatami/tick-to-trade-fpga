// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Loads the packet sets of tb/parser/make_test_vectors.py and sends them, for two testbenches

// The RX clock of the 10 Gb/s MAC, 161.13 MHz
localparam realtime CLOCK_PERIOD = 6.206ns;
localparam int LARGEST_FAILURE_COUNT_PRINTED = 5;
localparam int LARGEST_SET_WORDS = 200000;
localparam int NO_RESET = -1;

typedef enum {
    NO_GAPS,
    GAP_BEFORE_EVERY_WORD,
    ONE_IDLE_IN_33,
    RANDOM_GAPS,
    LONG_PAUSES
} gap_mode_t;

// The fields and widths must match make_test_vectors.py
typedef struct packed {
    logic [63:0] tdata;
    logic [7:0]  tkeep;
    logic        message_valid;
    logic        message_done;
    logic [15:0] first_byte;
    logic [5:0]  bytes_arrived;
    logic [15:0] message_length;
    logic [63:0] message_sequence;
    logic        malformed;
    logic        add_known;
    logic        shares_known;
    logic        operation_valid;
    logic [1:0]  kind;
    logic [63:0] reference;
    logic        is_buy;
    logic [31:0] shares;
    logic [31:0] price;
    logic [63:0] new_reference;
    logic        wrong_length;
    logic        halted;
} word_t;

typedef struct packed {
    logic [15:0] word_count;
    logic        reset_before;
    logic        bad_frame;
    logic        has_vlan_tag;
    logic [15:0] verdict_word;
    logic        forward;
    logic [63:0] first_sequence;
    logic [15:0] message_count;
    logic        gap;
    logic        seq_error;
} packet_t;

logic             clk = 1'b0;
logic             rst = 1'b1;
logic [63:0]      s_axis_tdata = '0;
logic [7:0]       s_axis_tkeep = '0;
logic             s_axis_tvalid = 1'b0;
logic             s_axis_tlast = 1'b0;
logic             s_axis_tuser = 1'b0;
logic             s_has_vlan_tag = 1'b0;
logic             s_count_arrives = 1'b0;
logic [15:0]      s_message_count = '0;
logic             s_verdict_valid = 1'b0;
logic             s_forward = 1'b0;
logic [63:0]      s_sequence = '0;
logic [15:0]      cfg_stock_number = '0;

always #(CLOCK_PERIOD / 2) clk = ~clk;

// The packet set of the current test
packet_t packets[];
string   descriptions[];
int      first_words[];
word_t   words[LARGEST_SET_WORDS];

// Which word the driver is sending, so a monitor needs nothing from the design to follow
int driven_packet_index = 0;
int driven_word_index = 0;
int words_since_idle = 0;
int words_sent = 0;

// The verdict on the last word sent, which mold_rx gives one cycle after that word
logic        next_verdict_valid = 1'b0;
logic        next_forward = 1'b0;
logic [63:0] next_sequence = '0;

// Drives X on everything the design must not look at
logic drive_unknowns = 1'b0;
// The MAC gives tuser a meaning on the last word only
logic random_early_tuser = 1'b0;

int words_checked = 0;
int wrong_words = 0;
int wrong_idle_cycles = 0;
int total_checks = 0;
int failed_checks = 0;

task automatic check_equal(input string check_name, input logic [31:0] actual,
                           input logic [31:0] expected);
    total_checks++;
    if (actual === expected) begin
        $display("  pass  %s: %0d", check_name, actual);
    end else begin
        failed_checks++;
        $display("  FAIL  %s: %0d, expected %0d", check_name, actual, expected);
    end
endtask

// A run has too many words to print them all, so only the first failures are printed
task automatic report_wrong_word(input int packet_index, input int word_index,
                                 input string actual_text, input string expected_text);
    wrong_words++;
    if (wrong_words <= LARGEST_FAILURE_COUNT_PRINTED) begin
        $display("  FAIL  %s, word %0d: %s, expected %s", descriptions[packet_index],
                 word_index, actual_text, expected_text);
    end
endtask

// These follow the timing of mold_rx. The verdict holds until the edge after the next word
task automatic drive_verdict_of_last_word();
    s_verdict_valid = next_verdict_valid;
    s_forward = next_forward;
    s_sequence = next_sequence;
endtask

// Everything but tvalid and the held verdict is random, because the design must ignore it
task automatic send_idle_cycles(input int cycle_count);
    repeat (cycle_count) begin
        @(negedge clk);
        s_axis_tvalid = 1'b0;
        s_axis_tdata = {$urandom, $urandom};
        drive_verdict_of_last_word();
        s_axis_tkeep = 8'($urandom);
        {s_axis_tlast, s_axis_tuser, s_has_vlan_tag, s_count_arrives} = 4'($urandom);
        s_message_count = 16'($urandom);
        if (drive_unknowns) begin
            {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser} = 'x;
            {s_has_vlan_tag, s_count_arrives, s_message_count} = 'x;
        end
        words_since_idle = 0;
    end
endtask

// The idle cycles before the reset let the last word leave the design
task automatic apply_reset();
    send_idle_cycles(4);
    rst = 1'b1;
    {next_verdict_valid, next_forward} = 2'b00;
    send_idle_cycles(2);
    rst = 1'b0;
endtask

task automatic send_gap(input gap_mode_t gap_mode);
    case (gap_mode)
        GAP_BEFORE_EVERY_WORD: send_idle_cycles(1);
        ONE_IDLE_IN_33: if (words_since_idle == 32) send_idle_cycles(1);
        RANDOM_GAPS: if ($urandom_range(2) == 0) send_idle_cycles($urandom_range(3, 1));
        LONG_PAUSES: send_idle_cycles(50);
        default: ;
    endcase
endtask

// A reset on one of the words lasts 1 cycle, so the next word already counts again
task automatic send_words(input int packet_index, input int word_count, input gap_mode_t gap_mode,
                          input int reset_word_index = NO_RESET);
    packet_t packet;
    logic    verdict_reached;
    packet = packets[packet_index];
    for (int word_index = 0; word_index < word_count; word_index++) begin
        send_gap(gap_mode);
        @(negedge clk);
        drive_verdict_of_last_word();
        verdict_reached = word_index >= packet.verdict_word;
        s_axis_tvalid = 1'b1;
        s_axis_tdata = words[first_words[packet_index] + word_index].tdata;
        s_axis_tkeep = words[first_words[packet_index] + word_index].tkeep;
        s_axis_tlast = word_index == packet.word_count - 1;
        s_axis_tuser = s_axis_tlast ? packet.bad_frame : random_early_tuser && 1'($urandom);
        rst = word_index == reset_word_index;
        for (int column = 0; column < 8; column++) begin
            if (drive_unknowns && !s_axis_tkeep[column]) s_axis_tdata[8 * column +: 8] = 'x;
        end
        s_has_vlan_tag = packet.has_vlan_tag && word_index >= 2;
        // The count also arrives in a packet that mold_rx then refuses
        s_count_arrives = word_index == packet.verdict_word;
        s_message_count = s_count_arrives ? packet.message_count : 16'($urandom);
        next_verdict_valid = verdict_reached;
        next_forward = verdict_reached && packet.forward;
        next_sequence = verdict_reached ? packet.first_sequence : {$urandom, $urandom};
        driven_packet_index = packet_index;
        driven_word_index = word_index;
        words_since_idle++;
        if (rst) {next_verdict_valid, next_forward} = 2'b00; else words_sent++;
    end
endtask

task automatic send_all_packets(input gap_mode_t gap_mode);
    foreach (packets[packet_index]) begin
        if (packets[packet_index].reset_before) apply_reset();
        send_words(packet_index, packets[packet_index].word_count, gap_mode);
    end
endtask

function automatic string read_line(input int file_handle, input string file_path);
    string line;
    if ($fgets(line, file_handle) == 0) $fatal(1, "%s ends too early", file_path);
    return line.substr(0, line.len() - 2);
endfunction

task automatic load_packet_set(input string file_name, output logic file_found);
    string   directory;
    string   file_path;
    int      file_handle;
    int      packet_count;
    int      word_count;
    if (!$value$plusargs("vector_directory=%s", directory)) directory = "build/parser";
    file_path = {directory, "/", file_name};
    file_handle = $fopen(file_path, "r");
    file_found = file_handle != 0;
    if (!file_found) return;

    if ($sscanf(read_line(file_handle, file_path), "%h %d", cfg_stock_number, packet_count) != 2)
        $fatal(1, "%s has a malformed header", file_path);
    packets = new[packet_count];
    descriptions = new[packet_count];
    first_words = new[packet_count];
    word_count = 0;
    foreach (packets[packet_index]) begin
        descriptions[packet_index] = read_line(file_handle, file_path);
        first_words[packet_index] = word_count;
        if ($fscanf(file_handle, "%h\n", packets[packet_index]) != 1)
            $fatal(1, "%s has a malformed packet: %s", file_path, descriptions[packet_index]);
        word_count += int'(packets[packet_index].word_count);
    end
    if (word_count > LARGEST_SET_WORDS) $fatal(1, "%s has too many words", file_path);
    // Words left over from another set must never pass as words of this one
    foreach (words[word_index]) words[word_index] = 'x;
    $readmemh({file_path.substr(0, file_path.len() - 5), ".hex"}, words, 0, word_count - 1);
    $fclose(file_handle);
endtask

task automatic begin_loaded_test();
    apply_reset();
    words_sent = 0;
    words_checked = 0;
    wrong_words = 0;
    wrong_idle_cycles = 0;
endtask

task automatic start_test(input string file_name);
    logic file_found;
    load_packet_set(file_name, file_found);
    if (!file_found) $fatal(1, "%s is missing. Run make_test_vectors.py first", file_name);
    begin_loaded_test();
endtask

task automatic finish_test();
    send_idle_cycles(6);
    @(posedge clk);
    check_equal("words checked", words_checked, words_sent);
    check_equal($sformatf("wrong words of %0d", words_checked), wrong_words, 0);
    check_equal("cycles with an output that no word caused", wrong_idle_cycles, 0);
endtask

task automatic run_all_tests();
    logic day_found;

    // Test 1, ITCH: every used type at all 8 byte positions, with and without a VLAN tag
    $display("Test 1: ITCH, every used type at all 8 byte positions, tagged and untagged");
    start_test("vectors_alignment.txt");
    send_all_packets(NO_GAPS);
    finish_test();

    // Test 2, AXI-Stream: the same packets with an idle cycle before every word
    $display("Test 2: AXI-Stream, an idle cycle before every word");
    start_test("vectors_alignment.txt");
    send_all_packets(GAP_BEFORE_EVERY_WORD);
    finish_test();

    // Test 3, MoldUDP64 and ITCH: malformed, cut off and wrong-length packets
    $display("Test 3: MoldUDP64 and ITCH, malformed, cut off and wrong-length packets");
    start_test("vectors_errors.txt");
    send_all_packets(NO_GAPS);
    finish_test();

    // Test 4, register control: reset forgets a half-sent packet
    $display("Test 4: register control, reset in the middle of a packet");
    start_test("vectors_alignment.txt");
    for (int word_count = 1; word_count < 40; word_count++) begin
        send_words(9, word_count, NO_GAPS);
        apply_reset();
        send_words(1, packets[1].word_count, NO_GAPS);
        apply_reset();
    end
    finish_test();

    // Test 5, MoldUDP64 and ITCH: a long random run with random idle cycles
    $display("Test 5: MoldUDP64 and ITCH, long random run with random idle cycles");
    start_test("vectors_random.txt");
    send_all_packets(RANDOM_GAPS);
    finish_test();

    // Test 6, ITCH: one minute of SPY from a real NASDAQ day, if it is present
    $display("Test 6: ITCH, the first minute of SPY after the open on a real day");
    load_packet_set("vectors_day.txt", day_found);
    if (day_found) begin
        begin_loaded_test();
        send_all_packets(ONE_IDLE_IN_33);
        finish_test();
    end else begin
        $display("  SKIP  vectors_day.txt is not present");
    end

    // Test 7, MoldUDP64 and ITCH: shortest and longest messages, extreme fields, both halts
    $display("Test 7: MoldUDP64 and ITCH, extreme lengths, counts and fields, both halts");
    start_test("vectors_edge.txt");
    send_all_packets(NO_GAPS);
    finish_test();

    // Test 8, AXI-Stream: X on every input that has no meaning in that cycle
    $display("Test 8: AXI-Stream, X while tvalid is low and in unused bytes");
    drive_unknowns = 1'b1;
    start_test("vectors_errors.txt");
    send_all_packets(RANDOM_GAPS);
    finish_test();
    start_test("vectors_edge.txt");
    send_all_packets(RANDOM_GAPS);
    finish_test();
    drive_unknowns = 1'b0;

    // Test 9, register control: a 1-cycle reset on every word, with no idle cycle around it
    $display("Test 9: register control, 1-cycle reset on every word of a packet");
    start_test("vectors_alignment.txt");
    for (int word_index = 0; word_index < 40; word_index++) begin
        send_words(9, word_index + 1, NO_GAPS, word_index);
        send_words(1, packets[1].word_count, NO_GAPS);
    end
    finish_test();

    // Test 10, AXI-Stream: tuser before the last word does not make a packet bad
    $display("Test 10: AXI-Stream, tuser before the last word is ignored");
    random_early_tuser = 1'b1;
    start_test("vectors_errors.txt");
    send_all_packets(NO_GAPS);
    finish_test();
    random_early_tuser = 1'b0;

    // Test 11, AXI-Stream: 50 idle cycles before every word
    $display("Test 11: AXI-Stream, 50 idle cycles before every word");
    start_test("vectors_alignment.txt");
    send_all_packets(LONG_PAUSES);
    finish_test();

    // Test 12, ITCH: stock numbers of all 0 and all 1 bits
    $display("Test 12: ITCH, stock numbers of all 0 and all 1 bits");
    start_test("vectors_stock_zero.txt");
    send_all_packets(NO_GAPS);
    finish_test();
    start_test("vectors_stock_ones.txt");
    send_all_packets(NO_GAPS);
    finish_test();

    $display("%s: %0d of %0d checks failed", failed_checks == 0 ? "PASS" : "FAIL",
             failed_checks, total_checks);
endtask
