# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of trigger and order_tx: when an order frame starts and where it goes"""

import ipaddress
import struct
from dataclasses import dataclass
from enum import Enum

from book_model import Book
from itch import BookOperation, Kind

ORDER_FRAME_BYTES = 60
IPV4_ETHERTYPE = 0x0800
UDP_PROTOCOL = 17


class StartPoint(Enum):
    """How much of the Add message must have arrived before the order frame starts"""

    STOCK = "after the stock is known"
    SHARES = "after the side and shares are known"
    PRICE = "after the price is known, so without guessing"


@dataclass(frozen=True)
class TriggerSettings:
    """Values the design reads from registers"""

    start_point: StartPoint = StartPoint.SHARES
    minimum_shares: int = 100
    order_shares: int = 100
    maximum_order_shares: int = 100
    # 50 cents, in units of $0.0001
    maximum_price_step: int = 5000
    maximum_frames_per_second: int = 1000
    maximum_total_shares: int = 10_000


@dataclass(frozen=True)
class OrderFrame:
    """One order frame that was started. It goes to the discard address if not committed"""

    committed: bool
    price: int
    shares: int
    order_number: int
    sequence: int


class Trigger:
    """Decides on orders. It does not model timing: 16-cycle spacing, late commits, settled"""

    def __init__(self, settings: TriggerSettings) -> None:
        self.settings = settings
        self.armed = False
        self.kill_switch = False
        self.halted = False
        self.frames_started = 0
        self.rate_window = -1
        self.frames_in_window = 0
        self.rate_blocked = 0
        self.total_blocked = 0
        self.committed_shares = 0

    def evaluate(self, operation: BookOperation, book: Book, sequence: int, second: int,
                 packet_has_flag: bool, bad_packet_is_known: bool) -> OrderFrame | None:
        """Return the frame a message starts, if any. Call it before the book applies the message"""
        settings = self.settings
        if operation.kind is not Kind.ADD:
            return None
        if (not self.armed or self.kill_switch or self.halted or book.is_stale
                or packet_has_flag):
            return None

        shares_pass = operation.is_buy and operation.shares >= settings.minimum_shares
        price_passes = (book.best_bid is not None
                        and book.best_bid < operation.price
                        <= book.best_bid + settings.maximum_price_step)
        committed = (shares_pass and price_passes and not bad_packet_is_known
                     and settings.order_shares <= settings.maximum_order_shares)
        starts = {StartPoint.STOCK: True, StartPoint.SHARES: shares_pass,
                  StartPoint.PRICE: committed}[settings.start_point]
        if not starts:
            return None

        # Discarded frames count too, so the limit has to stop the frame itself
        if second != self.rate_window:
            self.rate_window = second
            self.frames_in_window = 0
        if self.frames_in_window >= settings.maximum_frames_per_second:
            self.rate_blocked += 1
            return None
        if self.committed_shares + settings.order_shares > settings.maximum_total_shares:
            self.total_blocked += 1
            return None
        if committed:
            self.committed_shares += settings.order_shares
        self.frames_in_window += 1
        self.frames_started += 1
        return OrderFrame(committed, operation.price, settings.order_shares,
                          self.frames_started, sequence & 0xFFFF_FFFF)


@dataclass(frozen=True)
class OrderAddresses:
    """Addresses in the order frame. Both destinations must give the same IPv4 checksum"""

    destination_mac: bytes = bytes.fromhex("020000000001")
    source_mac: bytes = bytes.fromhex("020000000002")
    source_ip: str = "192.168.10.1"
    exchange_ip: str = "192.168.10.2"
    discard_ip: str = "172.16.30.154"
    source_port: int = 5001
    destination_port: int = 5002


def ones_complement_sum(data: bytes) -> int:
    """Add 16-bit words and carry the overflow back in, as the IPv4 checksum does"""
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total > 0xFFFF:
        total = (total & 0xFFFF) + (total >> 16)
    return total


def build_order_frame(order: OrderFrame, addresses: OrderAddresses) -> bytes:
    """Return the 60 bytes handed to the Ethernet block, which adds the 4-byte checksum"""
    destination_ip = addresses.exchange_ip if order.committed else addresses.discard_ip
    payload = struct.pack("!ccIIII", b"O", b"B", order.price, order.shares,
                          order.order_number & 0xFFFF_FFFF, order.sequence)
    udp_length = 8 + len(payload)
    udp_header = struct.pack("!HHHH", addresses.source_port, addresses.destination_port,
                             udp_length, 0)

    def ip_header(checksum: int) -> bytes:
        return struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + udp_length, 0, 0, 64, UDP_PROTOCOL,
                           checksum, ipaddress.IPv4Address(addresses.source_ip).packed,
                           ipaddress.IPv4Address(destination_ip).packed)

    checksum = 0xFFFF ^ ones_complement_sum(ip_header(0))
    ethernet_header = (addresses.destination_mac + addresses.source_mac
                       + IPV4_ETHERTYPE.to_bytes(2, "big"))
    return ethernet_header + ip_header(checksum) + udp_header + payload
