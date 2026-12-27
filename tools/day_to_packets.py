# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Turn NASDAQ ITCH 5.0 messages into Ethernet frames, saved as a pcap with its settings"""

import argparse
import gzip
import ipaddress
import json
import struct
import sys
from collections.abc import Iterable, Iterator
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "tb" / "models"))

from book_model import LEVEL_COUNT, PRICE_UNITS_PER_LEVEL
from itch import Kind, decode_operation, stock_number

NANOSECONDS_PER_SECOND = 1_000_000_000
MARKET_OPEN = (9 * 3600 + 30 * 60) * NANOSECONDS_PER_SECOND

FEED_IP = "233.54.12.111"
FEED_PORT = 26477
SOURCE_IP = "10.0.0.1"
SOURCE_PORT = 5000
SOURCE_MAC = bytes.fromhex("020000000001")
VLAN_TAG = struct.pack("!HH", 0x8100, 141)
SESSION = b"REPLAY0001"

# 1,500 bytes of IP packet, less the IPv4, UDP and MoldUDP64 headers
LARGEST_MESSAGE_BLOCK_BYTES = 1500 - 20 - 8 - 20
NANOSECOND_PCAP_MAGIC = 0xA1B23C4D
ETHERNET_LINK_TYPE = 1


@dataclass
class LiveOrder:
    """An order that is open at some moment of the day"""

    is_buy: bool
    shares: int
    price: int


def read_messages(path: Path) -> Iterator[bytes]:
    """Yield each message of a file in which every message follows its 2-byte length"""
    open_file = gzip.open if path.suffix == ".gz" else open
    with open_file(path, "rb") as day_file:
        while length_bytes := day_file.read(2):
            length = int.from_bytes(length_bytes, "big")
            message = day_file.read(length)
            if len(length_bytes) != 2 or len(message) != length:
                raise ValueError(f"{path} ends in the middle of a message")
            yield message


def message_time(message: bytes) -> int:
    """Return nanoseconds since midnight"""
    return int.from_bytes(message[5:11], "big")


def find_stock_number(messages: Iterable[bytes], stock: str) -> int:
    """Return the number NASDAQ gave a stock for the day"""
    padded_stock = stock.encode("ascii").ljust(8)
    for message in messages:
        if message[:1] == b"R" and message[11:19] == padded_stock:
            return stock_number(message)
    raise ValueError(f"{stock} is not in the file")


def live_orders_at(messages: Iterable[bytes], wanted_stock: int,
                   end_time: int) -> dict[int, LiveOrder]:
    """Return the orders of a stock that are open just before a time of day"""
    orders: dict[int, LiveOrder] = {}
    for message in messages:
        if message_time(message) >= end_time:
            break
        operation = decode_operation(message)
        if operation is None or stock_number(message) != wanted_stock:
            continue
        if operation.kind is Kind.ADD:
            orders[operation.reference] = LiveOrder(operation.is_buy, operation.shares,
                                                    operation.price)
        elif operation.kind is Kind.REDUCE:
            order = orders[operation.reference]
            order.shares -= operation.shares
            if order.shares == 0:
                del orders[operation.reference]
        else:
            order = orders.pop(operation.reference)
            if operation.kind is Kind.REPLACE:
                orders[operation.new_reference] = LiveOrder(order.is_buy, operation.shares,
                                                            operation.price)
    return orders


def window_base_for(orders: dict[int, LiveOrder]) -> int:
    """Return the lowest price of a window centred between the best bid and the best ask"""
    best_bid = max(order.price for order in orders.values() if order.is_buy)
    best_ask = min(order.price for order in orders.values() if not order.is_buy)
    middle_level = (best_bid + best_ask) // 2 // PRICE_UNITS_PER_LEVEL
    return max(0, middle_level - LEVEL_COUNT // 2) * PRICE_UNITS_PER_LEVEL


def starting_book_messages(orders: dict[int, LiveOrder], stock: str, wanted_stock: int,
                           start_time: int) -> Iterator[bytes]:
    """Yield an Add message for each open order, so that a run can start in mid-day"""
    for reference, order in orders.items():
        yield struct.pack("!cHH6sQcI8sI", b"A", wanted_stock, 0, start_time.to_bytes(6, "big"),
                          reference, b"B" if order.is_buy else b"S", order.shares,
                          stock.encode("ascii").ljust(8), order.price)


def group_messages(messages: Iterable[bytes], grouping_time: int) -> Iterator[list[bytes]]:
    """Group messages that are close in time and fit in one packet"""
    group: list[bytes] = []
    group_bytes = 0
    for message in messages:
        too_late = group and message_time(message) - message_time(group[0]) > grouping_time
        too_big = group_bytes + 2 + len(message) > LARGEST_MESSAGE_BLOCK_BYTES
        if group and (too_late or too_big):
            yield group
            group = []
            group_bytes = 0
        group.append(message)
        group_bytes += 2 + len(message)
    if group:
        yield group


def mold_packet(sequence: int, messages: list[bytes]) -> bytes:
    """Return a MoldUDP64 packet"""
    blocks = b"".join(len(message).to_bytes(2, "big") + message for message in messages)
    return struct.pack("!10sQH", SESSION, sequence, len(messages)) + blocks


def ethernet_frame(payload: bytes, has_vlan_tag: bool, feed_ip: str = FEED_IP,
                   feed_port: int = FEED_PORT) -> bytes:
    """Return a UDP packet to the feed, without the Ethernet checksum"""
    feed_address = ipaddress.IPv4Address(feed_ip).packed
    # IPv4 multicast maps the low 23 bits of the address into 01:00:5e:00:00:00
    feed_mac = bytes((0x01, 0x00, 0x5E, feed_address[1] & 0x7F, *feed_address[2:]))
    udp_length = 8 + len(payload)
    ip_fields = (0x45, 0, 20 + udp_length, 0, 0, 64, 17)
    addresses = (ipaddress.IPv4Address(SOURCE_IP).packed, feed_address)
    checksum = sum(struct.unpack("!10H", struct.pack("!BBHHHBBH4s4s", *ip_fields, 0, *addresses)))
    checksum = (checksum & 0xFFFF) + (checksum >> 16)
    checksum = 0xFFFF ^ ((checksum & 0xFFFF) + (checksum >> 16))
    return (feed_mac + SOURCE_MAC + (VLAN_TAG if has_vlan_tag else b"") + b"\x08\x00"
            + struct.pack("!BBHHHBBH4s4s", *ip_fields, checksum, *addresses)
            + struct.pack("!HHHH", SOURCE_PORT, feed_port, udp_length, 0) + payload)


def write_pcap(path: Path, timed_frames: Iterable[tuple[int, bytes]]) -> int:
    """Write frames with nanosecond times, and return how many there were"""
    frame_count = 0
    with path.open("wb") as pcap_file:
        pcap_file.write(struct.pack("<IHHiIII", NANOSECOND_PCAP_MAGIC, 2, 4, 0, 0, 65535,
                                    ETHERNET_LINK_TYPE))
        for time, frame in timed_frames:
            seconds, nanoseconds = divmod(time, NANOSECONDS_PER_SECOND)
            pcap_file.write(struct.pack("<IIII", seconds, nanoseconds, len(frame), len(frame)))
            pcap_file.write(frame)
            frame_count += 1
    return frame_count


def read_pcap(path: Path) -> Iterator[tuple[int, bytes]]:
    """Yield the time and bytes of each frame that write_pcap saved"""
    with path.open("rb") as pcap_file:
        if struct.unpack("<I", pcap_file.read(24)[:4])[0] != NANOSECOND_PCAP_MAGIC:
            raise ValueError(f"{path} was not written by this program")
        while record := pcap_file.read(16):
            seconds, nanoseconds, length, _ = struct.unpack("<IIII", record)
            yield seconds * NANOSECONDS_PER_SECOND + nanoseconds, pcap_file.read(length)


def time_of_day(text: str) -> int:
    """Read HH:MM or HH:MM:SS as nanoseconds since midnight"""
    parts = [int(part) for part in text.split(":")]
    if len(parts) not in (2, 3):
        raise argparse.ArgumentTypeError(f"{text} is not HH:MM or HH:MM:SS")
    hours, minutes, seconds = (*parts, 0)[:3]
    return (hours * 3600 + minutes * 60 + seconds) * NANOSECONDS_PER_SECOND


def convert(input_path: Path, output_path: Path, stock: str, start_time: int, end_time: int,
            grouping_time: int, has_vlan_tag: bool) -> dict[str, object]:
    """Write the packets of part of a day, and return the settings the design needs for them"""
    wanted_stock = find_stock_number(read_messages(input_path), stock)
    window_base = window_base_for(live_orders_at(read_messages(input_path), wanted_stock,
                                                 MARKET_OPEN))
    starting_orders = live_orders_at(read_messages(input_path), wanted_stock, start_time)

    def messages_in_range() -> Iterator[bytes]:
        yield from starting_book_messages(starting_orders, stock, wanted_stock, start_time)
        for message in read_messages(input_path):
            if message_time(message) >= end_time:
                return
            if message_time(message) >= start_time:
                yield message

    message_count = 0

    def timed_frames() -> Iterator[tuple[int, bytes]]:
        nonlocal message_count
        for group in group_messages(messages_in_range(), grouping_time):
            packet = mold_packet(message_count + 1, group)
            message_count += len(group)
            yield message_time(group[-1]), ethernet_frame(packet, has_vlan_tag)

    frame_count = write_pcap(output_path, timed_frames())
    return {"feed_ip": FEED_IP, "feed_port": FEED_PORT, "stock": stock,
            "stock_number": wanted_stock, "window_base": window_base,
            "starting_orders": len(starting_orders), "messages": message_count,
            "frames": frame_count}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="a day file, or the output of extract_stock")
    parser.add_argument("output", type=Path, help="the pcap to write, with a .json beside it")
    parser.add_argument("--stock", default="SPY")
    parser.add_argument("--start", type=time_of_day, default=MARKET_OPEN)
    parser.add_argument("--end", type=time_of_day, default=time_of_day("10:30"))
    parser.add_argument("--group-ns", type=int, default=1000,
                        help="put messages this close in time in one packet, which is a guess, "
                             "because day files do not say how messages were packed")
    parser.add_argument("--untagged", action="store_true", help="leave out the VLAN tag")
    arguments = parser.parse_args()

    arguments.output.parent.mkdir(parents=True, exist_ok=True)
    settings = convert(arguments.input, arguments.output, arguments.stock, arguments.start,
                       arguments.end, arguments.group_ns, not arguments.untagged)
    arguments.output.with_suffix(".json").write_text(json.dumps(settings, indent=2) + "\n",
                                                     encoding="ascii", newline="\n")
    print(f"Wrote {arguments.output}: {settings}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
