# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write the packet sets that realign_tb and itch_decode_tb read, with the outputs of each word"""

import random
import struct
import sys
from dataclasses import dataclass, replace
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
for module_directory in ("tb/models", "tb/pkt_filter", "tools"):
    sys.path.insert(0, str(REPO_ROOT / module_directory))

from scapy.utils import RawPcapReader

from day_to_packets import ethernet_frame
from itch import (MESSAGE_BYTES, MESSAGE_LENGTH_BYTES, SHORTEST_MESSAGE_BYTES, HaltState, Kind,
                  decode_operation)

WORD_BYTES = 8
UNTAGGED_HEADER_BYTES = 42
TAGGED_HEADER_BYTES = 46
MOLD_HEADER_BYTES = 20
MESSAGE_REGISTER_BYTES = 40
NO_VERDICT_WORD = 9999

STOCK_NUMBER = 0x1D1B
STOCK_BYTES = 3
ADD_SHARES_BYTES = 24
HALT_BYTES = {b"H": 20, b"h": 21}
OPERATION_BYTES = {b"A": 36, b"F": 36, b"E": 23, b"C": 23, b"X": 23, b"D": 19, b"U": 35}
KIND_CODES = {Kind.ADD: 0, Kind.REDUCE: 1, Kind.DELETE: 2, Kind.REPLACE: 3}
UNUSED_TYPES = b"SRYLVWKJQBPIN"

# The first word belongs to the Ethernet header, so these are the sizes of a whole frame
LONG_FRAME_BYTES = (1518, 9000)
# The largest and smallest stock numbers. The message register can hold 0 before any message
EXTREME_STOCK_NUMBERS = {"zero": 0, "ones": 0xFFFF}

RANDOM_SEED = 2026
RANDOM_PACKET_COUNT = 3000

OUTPUT_DIRECTORY = REPO_ROOT / "build" / "parser"
DAY_PCAP_PATH = REPO_ROOT / "build" / "day" / "spy_open.pcap"


@dataclass(frozen=True)
class Stimulus:
    """One packet to send, and what mold_rx says about it"""

    description: str
    frame: bytes
    has_vlan_tag: bool
    message_count: int
    first_sequence: int = 0x0102030405060708
    is_feed_packet: bool = True
    forward: bool = True
    is_good: bool = True
    gap: bool = False
    seq_error: bool = False
    reset_before: bool = False


@dataclass
class ExpectedWord:
    """What realign and itch_decode must send for one word of a packet"""

    message_valid: bool = False
    message_done: bool = False
    first_byte: int = 0
    bytes_arrived: int = 0
    message_length: int = 0
    message_sequence: int = 0
    malformed: bool = False
    add_known: bool = False
    shares_known: bool = False
    operation_valid: bool = False
    kind: int = 0
    reference: int = 0
    is_buy: bool = False
    shares: int = 0
    price: int = 0
    new_reference: int = 0
    wrong_length: bool = False
    halted: bool = False

    def fields(self) -> list[tuple[int, int]]:
        """Return (value, bit width) pairs in the order of word_t in parser_driver.svh"""
        return [(self.message_valid, 1), (self.message_done, 1), (self.first_byte, 16),
                (self.bytes_arrived, 6), (self.message_length, 16), (self.message_sequence, 64),
                (self.malformed, 1), (self.add_known, 1), (self.shares_known, 1),
                (self.operation_valid, 1), (self.kind, 2), (self.reference, 64),
                (self.is_buy, 1), (self.shares, 32), (self.price, 32), (self.new_reference, 64),
                (self.wrong_length, 1), (self.halted, 1)]


def packed_hex(fields: list[tuple[int, int]]) -> str:
    """Join (value, bit width) pairs into one number, as a SystemVerilog packed struct does"""
    total = 0
    for value, bit_width in fields:
        if value >> bit_width:
            raise ValueError(f"{value} does not fit in {bit_width} bits")
        total = (total << bit_width) | int(value)
    return f"{total:x}"


class Parser:
    """Works out every output from byte positions, without the shifting that the design does"""

    def __init__(self, cfg_stock_number: int) -> None:
        self.stock_number = cfg_stock_number
        self.halt_state = HaltState()

    def expected_words(self, stimulus: Stimulus) -> list[ExpectedWord]:
        frame = stimulus.frame
        last_word = (len(frame) - 1) // WORD_BYTES
        words = [ExpectedWord() for _ in range(last_word + 1)]
        halt_messages = {}
        if stimulus.is_feed_packet and stimulus.forward:
            position = MOLD_HEADER_BYTES + (TAGGED_HEADER_BYTES if stimulus.has_vlan_tag
                                            else UNTAGGED_HEADER_BYTES)
            for index in range(stimulus.message_count):
                first_byte = position + MESSAGE_LENGTH_BYTES
                if first_byte > len(frame):
                    words[last_word].malformed = True
                    break
                length = int.from_bytes(frame[position:first_byte], "big")
                if length < SHORTEST_MESSAGE_BYTES:
                    words[(first_byte - 1) // WORD_BYTES].malformed = True
                    break
                self.add_message(words, frame, first_byte, length,
                                 stimulus.first_sequence + index, halt_messages)
                position = first_byte + length
                if position > len(frame):
                    words[last_word].malformed = True
                    break
        for word_index, word in enumerate(words):
            self.halt_state.apply(halt_messages.get(word_index, b""))
            word.halted = self.halt_state.halted
        return words

    def add_message(self, words: list[ExpectedWord], frame: bytes, first_byte: int, length: int,
                    sequence: int, halt_messages: dict[int, bytes]) -> None:
        """Fill in the words that carry one message, which may be cut off by the packet's end"""
        end_byte = min(first_byte + length, len(frame))
        data = frame[first_byte:end_byte].ljust(length, b"\0")
        earlier_bytes = 0
        length_word = (first_byte - 1) // WORD_BYTES
        # The bytes that share a word with the length are sent with the next word
        for word_index in range(length_word + 1, (end_byte - 1) // WORD_BYTES + 1):
            word = words[word_index]
            arrived = min(MESSAGE_REGISTER_BYTES,
                          min((word_index + 1) * WORD_BYTES, end_byte) - first_byte)
            word.message_valid = True
            word.message_done = (word_index + 1) * WORD_BYTES >= first_byte + length <= len(frame)
            word.first_byte = first_byte
            word.bytes_arrived = arrived
            word.message_length = length
            word.message_sequence = sequence

            def just_arrived(field_end: int) -> bool:
                return earlier_bytes < field_end <= arrived

            message_type = data[:1]
            is_used = (arrived >= STOCK_BYTES and message_type in MESSAGE_BYTES
                       and int.from_bytes(data[1:3], "big") == self.stock_number)
            if is_used and length != MESSAGE_BYTES[message_type]:
                word.wrong_length = just_arrived(STOCK_BYTES)
            elif is_used and message_type in HALT_BYTES:
                if just_arrived(HALT_BYTES[message_type]):
                    halt_messages[word_index] = data
            elif is_used:
                operation = decode_operation(data)
                is_add = operation.kind is Kind.ADD
                word.add_known = is_add and just_arrived(STOCK_BYTES)
                word.shares_known = is_add and just_arrived(ADD_SHARES_BYTES)
                word.operation_valid = just_arrived(OPERATION_BYTES[message_type])
                word.kind = KIND_CODES[operation.kind]
                word.reference = operation.reference
                word.is_buy = operation.is_buy
                word.shares = operation.shares
                word.price = operation.price
                word.new_reference = operation.new_reference
            earlier_bytes = arrived


def message(rng: random.Random, message_type: bytes, length: int | None = None,
            stock_number: int = STOCK_NUMBER) -> bytes:
    """Return one ITCH message with random fields, in which every byte can take any value"""
    byte_count = length if length is not None else MESSAGE_BYTES[message_type]
    data = bytearray(message_type + stock_number.to_bytes(2, "big")
                     + rng.randbytes(max(0, byte_count - 3)))
    if message_type in (b"A", b"F") and byte_count > 19:
        data[19:20] = rng.choice((b"B", b"S"))
    if message_type == b"H" and byte_count > 19:
        data[19:20] = rng.choice((b"T", b"T", b"H", b"P", b"Q"))
    if message_type == b"h" and byte_count > 20:
        data[19:21] = rng.choice((b"Q", b"Q", b"B", b"X")) + rng.choice((b"H", b"T", b"T"))
    return bytes(data[:byte_count])


def unused_message(rng: random.Random, length: int) -> bytes:
    return message(rng, bytes([rng.choice(UNUSED_TYPES)]), length)


def packet(description: str, messages: list[bytes], tagged: bool, extra_bytes: bytes = b"",
           **options) -> Stimulus:
    payload = b"".join(len(data).to_bytes(2, "big") + data for data in messages)
    count = options.pop("message_count", len(messages))
    header = struct.pack("!10sQH", b"SESSION001", 0x0102030405060708, count)
    frame = ethernet_frame(header + payload + extra_bytes, tagged)
    return Stimulus(description, frame, tagged, count, **options)


def alignment_stimuli() -> list[Stimulus]:
    """Return every used type at all 8 byte positions, then the same for a one-message packet"""
    rng = random.Random(RANDOM_SEED)
    stimuli = []
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        for message_type in MESSAGE_BYTES:
            name = message_type.decode()
            stimuli.append(packet(f"{kind}, {name} alone", [message(rng, message_type)], tagged))
            for first_length in range(11, 19):
                stimuli.append(packet(
                    f"{kind}, {name} between messages of {first_length} and 12 bytes",
                    [unused_message(rng, first_length), message(rng, message_type),
                     unused_message(rng, 12)], tagged))
            stimuli.append(packet(f"{kind}, 30 of {name} back to back",
                                  [message(rng, message_type) for _ in range(30)], tagged))
    return stimuli


def error_stimuli() -> list[Stimulus]:
    """Return malformed packets, wrong lengths, other stocks and packets that are not forwarded"""
    rng = random.Random(RANDOM_SEED + 1)
    stimuli = []
    good_add = message(rng, b"A")
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        good = [message(rng, b"E"), good_add, message(rng, b"D")]
        whole = packet(f"{kind}, before errors", good, tagged)
        stimuli.append(whole)

        def add(description, *arguments, **options):
            # A good packet after each error shows that nothing is left over
            stimuli.append(packet(f"{kind}, {description}", *arguments, tagged, **options))
            stimuli.append(replace(whole, description=f"{kind}, good after {description}"))

        for length in (*range(11), 65535):
            for position in range(8):
                messages = [unused_message(rng, 11 + position)]
                bad_message = length.to_bytes(2, "big") + rng.randbytes(60)
                add(f"length {length} after a message of {11 + position}", messages,
                    extra_bytes=bad_message, message_count=3)
        for message_type, right_length in MESSAGE_BYTES.items():
            for length in {11, 12, right_length - 1, right_length + 1, right_length + 30}:
                add(f"{message_type.decode()} with {length} bytes",
                    [good_add, message(rng, message_type, length), good_add])
            add(f"{message_type.decode()} for another stock",
                [message(rng, message_type, stock_number=STOCK_NUMBER ^ 1),
                 message(rng, message_type, stock_number=STOCK_NUMBER ^ 0x100)])
        add("count too low", good + [good_add], message_count=3)
        add("count too high", good, message_count=4)
        add("count with no messages", [], message_count=1)
        add("heartbeat with extra bytes", [good_add], message_count=0)
        add("long unused messages", [unused_message(rng, 300), good_add,
                                     unused_message(rng, 41), good_add])
        add("not forwarded", good, forward=False, seq_error=True)
        add("not for the feed", good, is_feed_packet=False)
        add("not for the feed, corrupted", good, is_feed_packet=False, is_good=False)
        add("corrupted", good, is_good=False)
        add("gap", good, gap=True)
        for cut_length in range(1, len(whole.frame)):
            count_word_arrived = cut_length >= MOLD_HEADER_BYTES + (
                TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES)
            stimuli.append(replace(whole, description=f"{kind}, cut off at {cut_length}",
                                   frame=whole.frame[:cut_length], forward=count_word_arrived,
                                   seq_error=not count_word_arrived,
                                   is_good=cut_length % 2 == 0))
    return stimuli


def halt_message(message_type: bytes, state: bytes, market: bytes = b"Q") -> bytes:
    """Return a trading action (H) or an operational halt (h) for the stock"""
    data = bytearray(message_type + STOCK_NUMBER.to_bytes(2, "big")
                     + bytes(MESSAGE_BYTES[message_type] - 3))
    data[19:21] = state + b"\0" if message_type == b"H" else market + state
    return bytes(data)


def halt_stimuli(rng: random.Random, tagged: bool) -> list[Stimulus]:
    """Return both kinds of halt in one packet, in every order and state"""
    kind = "Tagged" if tagged else "Untagged"
    stimuli = []
    for first, second in ((b"H", b"h"), (b"h", b"H"), (b"H", b"H"), (b"h", b"h")):
        for first_state in (b"H", b"T"):
            for second_state in (b"H", b"T"):
                messages = [halt_message(first, first_state), halt_message(second, second_state)]
                stimuli.append(packet(
                    f"{kind}, {first.decode()} to {first_state.decode()} and"
                    f" {second.decode()} to {second_state.decode()}",
                    [*messages, message(rng, b"A")], tagged))
    resume = [halt_message(b"H", b"T"), halt_message(b"h", b"T")]
    # A halt that is cut off just before and just after its state arrives
    for message_type, state_byte in ((b"H", 19), (b"h", 20)):
        for missing_bytes in range(MESSAGE_BYTES[message_type] - state_byte + 2):
            whole = packet(f"{kind}, {message_type.decode()} without its last {missing_bytes}"
                           " bytes", [halt_message(message_type, b"H")], tagged)
            stimuli.append(replace(whole, frame=whole.frame[:len(whole.frame) - missing_bytes]))
            stimuli.append(packet(f"{kind}, trading again", resume, tagged))
    stimuli.append(packet(f"{kind}, halt in a packet that is not forwarded",
                          [halt_message(b"H", b"H")], tagged, forward=False, seq_error=True))
    stimuli.append(packet(f"{kind}, halt on another market",
                          [halt_message(b"h", b"H", market=b"B")], tagged))
    return stimuli


def edge_stimuli() -> list[Stimulus]:
    """Return the shortest and longest messages and packets, and extreme values in every field"""
    rng = random.Random(RANDOM_SEED + 3)
    stimuli = []
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        good_add = message(rng, b"A")
        first_byte = MOLD_HEADER_BYTES + MESSAGE_LENGTH_BYTES + (
            TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES)

        # The message register holds 40 bytes, and the packet ends at the last or first column
        for length in (11, 12, 18, 19, *range(38, 51), 255, 256, 257):
            for first_length in range(11, 19):
                stimuli.append(packet(f"{kind}, {length} bytes after {first_length}",
                                      [unused_message(rng, first_length),
                                       unused_message(rng, length)], tagged))
        for frame_bytes in LONG_FRAME_BYTES:
            room = frame_bytes - first_byte
            stimuli.append(packet(f"{kind}, one message fills {frame_bytes} bytes",
                                  [unused_message(rng, room)], tagged))
            stimuli.append(packet(f"{kind}, good add ends a packet of {frame_bytes} bytes",
                                  [unused_message(rng, room - 38), good_add], tagged))
            for name, length in (("shortest messages", 11), ("Deletes", 19)):
                count = (room + 2) // (length + 2)
                messages = [message(rng, b"D") if length == 19 else unused_message(rng, length)
                            for _ in range(count)]
                stimuli.append(packet(f"{kind}, {count} {name} back to back", messages, tagged))
        for length in (0x7FFF, 0x8000, 0xFF00):
            stimuli.append(packet(f"{kind}, length {length} in a short packet", [good_add],
                                  tagged, length.to_bytes(2, "big") + rng.randbytes(1400),
                                  message_count=2))
            stimuli.append(packet(f"{kind}, good after length {length}", [good_add], tagged))
        for count in (0xFFFE, 0x8000, 0x0100):
            stimuli.append(packet(f"{kind}, count {count} with 2 messages",
                                  [good_add, good_add], tagged, message_count=count))
        # The number of a message can carry into its high 32 bits inside a packet
        stimuli.append(packet(f"{kind}, number crosses 32 bits",
                              [message(rng, b"A") for _ in range(4)], tagged,
                              first_sequence=2**32 - 2))
        stimuli.append(packet(f"{kind}, number reaches the highest one",
                              [message(rng, b"A") for _ in range(3)], tagged,
                              first_sequence=2**64 - 3))

        for message_type, length in MESSAGE_BYTES.items():
            for fill in (0x00, 0xFF):
                data = message_type + STOCK_NUMBER.to_bytes(2, "big") + bytes([fill]) * (length - 3)
                stimuli.append(packet(f"{kind}, {message_type.decode()} of bytes {fill:02x}",
                                      [data, data], tagged))
        # Every value of the type byte, and every value of the side
        for start in range(0, 256, 32):
            stimuli.append(packet(
                f"{kind}, types {start} to {start + 31}",
                [bytes([value]) + STOCK_NUMBER.to_bytes(2, "big")
                 + rng.randbytes(MESSAGE_BYTES.get(bytes([value]), 30) - 3)
                 for value in range(start, start + 32)], tagged))
            stimuli.append(packet(
                f"{kind}, side {start} to {start + 31}",
                [good_add[:19] + bytes([value]) + good_add[20:]
                 for value in range(start, start + 32)], tagged))
        stimuli += halt_stimuli(rng, tagged)
    return stimuli


def extreme_stock_stimuli(cfg_stock_number: int) -> list[Stimulus]:
    """Return short, cut-off and whole packets for a stock number of all 0 or all 1 bits"""
    rng = random.Random(RANDOM_SEED + 4)
    stimuli = []
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        for message_type in MESSAGE_BYTES:
            name = message_type.decode()
            for stock_number in (cfg_stock_number, cfg_stock_number ^ 1, cfg_stock_number ^ 0x8000):
                stimuli.append(packet(f"{kind}, {name} for stock {stock_number}",
                                      [message(rng, message_type, stock_number=stock_number)] * 2,
                                      tagged))
        whole = packet(f"{kind}, whole",
                       [message(rng, b"A", stock_number=cfg_stock_number)], tagged)
        first_length = MOLD_HEADER_BYTES + (TAGGED_HEADER_BYTES if tagged
                                            else UNTAGGED_HEADER_BYTES)
        stimuli += [replace(whole, description=f"{kind}, cut off at {length}",
                            frame=whole.frame[:length])
                    for length in range(first_length, len(whole.frame) + 1)]
    return stimuli


def random_stimuli() -> list[Stimulus]:
    """Return the same long random run every time, with every kind of fault"""
    rng = random.Random(RANDOM_SEED + 2)
    used_types = list(MESSAGE_BYTES)
    stimuli = []
    for number in range(1, RANDOM_PACKET_COUNT + 1):
        messages = []
        for _ in range(rng.choice((0, 1, 1, 2, 3, 5, 12))):
            choice = rng.random()
            if choice < 0.75:
                messages.append(message(rng, rng.choice(used_types)))
            elif choice < 0.85:
                messages.append(message(rng, rng.choice(used_types), stock_number=1))
            elif choice < 0.88:
                messages.append(message(rng, rng.choice(used_types), rng.randrange(8, 60)))
            else:
                messages.append(unused_message(rng, rng.randrange(11, 60)))
        tagged = rng.random() < 0.5
        stimulus = packet(f"Random packet {number}", messages, tagged,
                          rng.randbytes(rng.choice((0, 0, 0, 7))),
                          is_good=rng.random() > 0.1, forward=rng.random() > 0.1,
                          is_feed_packet=rng.random() > 0.1, gap=rng.random() < 0.1,
                          reset_before=rng.random() < 0.01)
        header_bytes = MOLD_HEADER_BYTES + (TAGGED_HEADER_BYTES if tagged
                                            else UNTAGGED_HEADER_BYTES)
        if rng.random() < 0.1:
            cut_length = rng.randrange(header_bytes, len(stimulus.frame) + 1)
            stimulus = replace(stimulus, frame=stimulus.frame[:cut_length])
        stimuli.append(stimulus)
    return stimuli


def day_stimuli() -> list[Stimulus]:
    """Return the packets that day_to_packets.py made from the first minute of a real day"""
    stimuli = []
    with RawPcapReader(str(DAY_PCAP_PATH)) as reader:
        for number, (frame, _) in enumerate(reader, start=1):
            tagged = frame[12:14] == b"\x81\x00"
            header_bytes = TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES
            sequence, count = struct.unpack_from("!QH", frame, header_bytes + 10)
            stimuli.append(Stimulus(f"Day packet {number}", frame, tagged, count, sequence))
    return stimuli


def packet_set_text(stimuli: list[Stimulus], cfg_stock_number: int) -> tuple[str, str]:
    """Return the text of the packet file and of the file with the words of all packets"""
    lines = [f"{cfg_stock_number:04x} {len(stimuli)}"]
    word_lines = []
    parser = Parser(cfg_stock_number)
    for stimulus in stimuli:
        if stimulus.reset_before:
            parser = Parser(cfg_stock_number)
        expected_words = parser.expected_words(stimulus)
        count_word = 8 if stimulus.has_vlan_tag else 7
        verdict_word = (min(count_word, len(expected_words) - 1) if stimulus.is_feed_packet
                        else NO_VERDICT_WORD)
        lines.append(stimulus.description)
        lines.append(packed_hex([
            (len(expected_words), 16), (stimulus.reset_before, 1), (not stimulus.is_good, 1),
            (stimulus.has_vlan_tag, 1), (verdict_word, 16), (stimulus.forward, 1),
            (stimulus.first_sequence, 64), (stimulus.message_count, 16), (stimulus.gap, 1),
            (stimulus.seq_error, 1)]))
        for word_index, expected in enumerate(expected_words):
            valid_bytes = stimulus.frame[word_index * WORD_BYTES:(word_index + 1) * WORD_BYTES]
            # Unused bytes are 0, which reads as a length or a field if the design ignores tkeep
            word_lines.append(packed_hex([(int.from_bytes(valid_bytes, "little"), 64),
                                          ((1 << len(valid_bytes)) - 1, 8),
                                          *expected.fields()]))
    return "\n".join(lines) + "\n", "\n".join(word_lines) + "\n"


def write_packet_set(file_name: str, stimuli: list[Stimulus],
                     cfg_stock_number: int = STOCK_NUMBER) -> None:
    path = OUTPUT_DIRECTORY / file_name
    packet_text, word_text = packet_set_text(stimuli, cfg_stock_number)
    path.write_text(packet_text, encoding="ascii", newline="\n")
    # The simulator reads one large file of numbers much faster than line by line
    path.with_suffix(".hex").write_text(word_text, encoding="ascii", newline="\n")
    print(f"Wrote {path}: {len(stimuli)} packets")


def main() -> int:
    OUTPUT_DIRECTORY.mkdir(parents=True, exist_ok=True)
    write_packet_set("vectors_alignment.txt", alignment_stimuli())
    write_packet_set("vectors_errors.txt", error_stimuli())
    write_packet_set("vectors_random.txt", random_stimuli())
    write_packet_set("vectors_edge.txt", edge_stimuli())
    for name, stock_number in EXTREME_STOCK_NUMBERS.items():
        write_packet_set(f"vectors_stock_{name}.txt", extreme_stock_stimuli(stock_number),
                         stock_number)

    # Remove an old set first, so the testbenches never replay a day that is gone
    (OUTPUT_DIRECTORY / "vectors_day.txt").unlink(missing_ok=True)
    if DAY_PCAP_PATH.exists():
        stimuli = day_stimuli()
        first_message = MOLD_HEADER_BYTES + MESSAGE_LENGTH_BYTES + (
            TAGGED_HEADER_BYTES if stimuli[0].has_vlan_tag else UNTAGGED_HEADER_BYTES)
        stock_bytes = stimuli[0].frame[first_message + 1:first_message + 3]
        write_packet_set("vectors_day.txt", stimuli, int.from_bytes(stock_bytes, "big"))
    else:
        print(f"SKIP: {DAY_PCAP_PATH} is not present, so there is no day set")
    return 0


if __name__ == "__main__":
    sys.exit(main())
