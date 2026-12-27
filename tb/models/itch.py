# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of realign and itch_decode: split a packet into messages and read their fields"""

from dataclasses import dataclass
from enum import Enum

MOLD_HEADER_BYTES = 20
MESSAGE_LENGTH_BYTES = 2
# Every ITCH message starts with an 11-byte header: type, stock number, tracking number, time
SHORTEST_MESSAGE_BYTES = 11

# The message types the design uses, and the length each must have
MESSAGE_BYTES = {b"A": 36, b"F": 40, b"E": 31, b"C": 36, b"X": 23, b"D": 19, b"U": 35, b"H": 25,
                 b"h": 21}

TRADING_STATE = b"T"
NASDAQ_MARKET = b"Q"


class Kind(Enum):
    """What a message does to the book"""

    ADD = "add an order"
    REDUCE = "remove shares from an order"
    DELETE = "remove an order"
    REPLACE = "remove an order and add a new one on the same side"


@dataclass(frozen=True)
class BookOperation:
    """One change to the book. Fields the message does not carry stay at their defaults"""

    kind: Kind
    reference: int
    is_buy: bool = False
    shares: int = 0
    price: int = 0
    new_reference: int = 0


@dataclass(frozen=True)
class Message:
    """One ITCH message and the byte of the MoldUDP64 packet where it starts"""

    first_byte: int
    data: bytes


def split_messages(mold_packet: bytes, message_count: int) -> tuple[list[Message], bool]:
    """Return the whole messages of a packet, and whether the packet was malformed"""
    messages = []
    position = MOLD_HEADER_BYTES
    for _ in range(message_count):
        first_byte = position + MESSAGE_LENGTH_BYTES
        length = int.from_bytes(mold_packet[position:first_byte], "big")
        end_byte = first_byte + length
        if length < SHORTEST_MESSAGE_BYTES or end_byte > len(mold_packet):
            return messages, True
        messages.append(Message(first_byte, mold_packet[first_byte:end_byte]))
        position = end_byte
    return messages, False


def stock_number(message: bytes) -> int:
    """Return the stock number, which NASDAQ calls the stock locate"""
    return int.from_bytes(message[1:3], "big")


def has_wrong_length(message: bytes) -> bool:
    """Return whether a message type the design uses has a length it should not have"""
    return MESSAGE_BYTES.get(message[:1], len(message)) != len(message)


def decode_operation(message: bytes) -> BookOperation | None:
    """Return the book change a message asks for, or None if it does not change the book"""

    def field(first_byte: int, byte_count: int) -> int:
        return int.from_bytes(message[first_byte:first_byte + byte_count], "big")

    message_type = message[:1]
    if message_type in (b"A", b"F"):
        return BookOperation(Kind.ADD, field(11, 8), is_buy=message[19:20] == b"B",
                             shares=field(20, 4), price=field(32, 4))
    if message_type in (b"E", b"C", b"X"):
        return BookOperation(Kind.REDUCE, field(11, 8), shares=field(19, 4))
    if message_type == b"D":
        return BookOperation(Kind.DELETE, field(11, 8))
    if message_type == b"U":
        return BookOperation(Kind.REPLACE, field(11, 8), new_reference=field(19, 8),
                             shares=field(27, 4), price=field(31, 4))
    return None


class HaltState:
    """The two independent halts of a stock: everywhere (H), or on the NASDAQ exchange only (h)"""

    def __init__(self) -> None:
        self.trading_halted = False
        self.operational_halted = False

    def apply(self, message: bytes) -> None:
        """Update the state from a message. Types other than H and h change nothing"""
        if message[:1] == b"H":
            self.trading_halted = message[19:20] != TRADING_STATE
        elif message[:1] == b"h" and message[19:20] == NASDAQ_MARKET:
            self.operational_halted = message[20:21] != TRADING_STATE

    @property
    def halted(self) -> bool:
        return self.trading_halted or self.operational_halted
