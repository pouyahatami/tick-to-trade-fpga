// SPDX-FileCopyrightText: 2026 Pouya Hatami
// Copies one stock's messages, and the system events, out of a NASDAQ ITCH 5.0 day file
// Build: g++ -O2 -o build/extract_stock tools/extract_stock.cpp
// Run:   gzip -dc DAY.gz | build/extract_stock SPY > build/day/spy.itch

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

int main(int argument_count, char** arguments) {
    if (argument_count != 2 || std::strlen(arguments[1]) > 8) {
        std::fprintf(stderr, "Usage: extract_stock STOCK < day_file > stock_file\n");
        return 2;
    }
    std::string padded_stock = arguments[1];
    padded_stock.resize(8, ' ');

    std::vector<unsigned char> message(2 + 65535);
    std::vector<char> input_buffer(1 << 22);
    std::setvbuf(stdin, input_buffer.data(), _IOFBF, input_buffer.size());
    int wanted_stock_number = -1;
    unsigned long long messages_read = 0;
    unsigned long long messages_written = 0;
    char last_event = '?';

    while (std::fread(message.data(), 1, 2, stdin) == 2) {
        const size_t length = message[0] << 8 | message[1];
        const unsigned char* data = message.data() + 2;
        if (std::fread(message.data() + 2, 1, length, stdin) != length || length < 11) {
            std::fprintf(stderr, "The file is cut off or damaged after %llu messages\n",
                         messages_read);
            return 1;
        }
        messages_read++;
        const int stock_number = data[1] << 8 | data[2];
        if (data[0] == 'R' && std::memcmp(data + 11, padded_stock.data(), 8) == 0) {
            wanted_stock_number = stock_number;
        }
        if (data[0] == 'S') {
            last_event = static_cast<char>(data[11]);
        }
        if (data[0] == 'S' || stock_number == wanted_stock_number) {
            if (std::fwrite(message.data(), 1, length + 2, stdout) != length + 2) {
                std::fprintf(stderr, "Could not write the output\n");
                return 1;
            }
            messages_written++;
        }
    }
    std::fprintf(stderr, "Read %llu messages, wrote %llu. %s is stock number %d. Last event %c\n",
                 messages_read, messages_written, arguments[1], wanted_stock_number, last_event);
    // Event C marks the end of the day, so a file without it is not complete
    return wanted_stock_number >= 0 && last_event == 'C' ? 0 : 1;
}
