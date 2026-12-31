# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of the whole receive path: Ethernet frames in, order frames out"""

import sys
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pkt_filter"))

from book_model import Book, StaleReason
from itch import HaltState, decode_operation, has_wrong_length, split_messages, stock_number
from mold_rx_model import MoldRx
from pkt_filter_model import check_frame
from trigger_model import OrderFrame, Trigger, TriggerSettings

WORD_BYTES = 8
UNTAGGED_HEADER_BYTES = 42
TAGGED_HEADER_BYTES = 46
PRICE_LAST_BYTE = 35


@dataclass(frozen=True)
class FeedSettings:
    """Values the PC writes to registers before a run"""

    feed_ip: str
    feed_port: int
    stock_number: int
    window_base: int
    trigger: TriggerSettings = field(default_factory=TriggerSettings)


class Pipeline:
    """Every block after the Ethernet receiver, one frame at a time"""

    def __init__(self, settings: FeedSettings) -> None:
        self.settings = settings
        self.mold_rx = MoldRx()
        self.book = Book(settings.window_base)
        self.trigger = Trigger(settings.trigger)
        self.halt_state = HaltState()
        self.counters: Counter[str] = Counter()

    def receive_frame(self, frame: bytes, is_good: bool = True,
                      second: int = 0) -> list[OrderFrame]:
        """Process one frame without its checksum, and return the order frames it starts"""
        verdict = check_frame(frame, self.settings.feed_ip, self.settings.feed_port)
        self.counters["kept" if verdict.keep else "dropped"] += 1
        if not verdict.keep:
            return []

        header_bytes = TAGGED_HEADER_BYTES if verdict.has_vlan_tag else UNTAGGED_HEADER_BYTES
        mold_packet = frame[header_bytes:]
        mold = self.mold_rx.check_packet(mold_packet, is_good)
        # A corrupted packet can carry a wrong number, so it only counts as corrupted
        if is_good:
            self.counters["repeats"] += mold.repeat
            self.counters["seq_errors"] += mold.seq_error
            self.counters["gaps"] += mold.gap
            self.counters["lost_messages"] += mold.lost_messages

        orders = []
        if mold.forwarded:
            messages, malformed = split_messages(mold_packet, mold.message_count)
            last_word = (len(frame) - 1) // WORD_BYTES
            for index, message in enumerate(messages):
                price_word = (header_bytes + message.first_byte + PRICE_LAST_BYTE) // WORD_BYTES
                order = self.receive_message(message.data, mold.first_sequence + index, second,
                                             packet_has_flag=mold.gap,
                                             bad_packet_is_known=(not is_good
                                                                  and price_word >= last_word))
                if order is not None:
                    orders.append(order)
            if malformed:
                self.book.mark_stale(StaleReason.MALFORMED_PACKET)

        if not is_good:
            self.book.mark_stale(StaleReason.BAD_PACKET)
            self.counters["corrupted"] += 1
            self.counters["escaped"] += sum(order.committed for order in orders)
        elif mold.gap:
            self.book.mark_stale(StaleReason.SEQUENCE_GAP)
        elif mold.seq_error:
            self.book.mark_stale(StaleReason.SEQUENCE_ERROR)
        return orders

    def receive_message(self, message: bytes, sequence: int, second: int, packet_has_flag: bool,
                        bad_packet_is_known: bool) -> OrderFrame | None:
        """Process one ITCH message, and return the order frame it starts, if any"""
        if stock_number(message) != self.settings.stock_number:
            return None
        if has_wrong_length(message):
            self.book.mark_stale(StaleReason.WRONG_LENGTH)
            return None
        self.halt_state.apply(message)
        self.trigger.halted = self.halt_state.halted
        self.check_for_crossed_book()
        operation = decode_operation(message)
        if operation is None:
            return None
        order = self.trigger.evaluate(operation, self.book, sequence, second, packet_has_flag,
                                      bad_packet_is_known)
        self.book.apply(operation)
        self.check_for_crossed_book()
        return order

    def check_for_crossed_book(self) -> None:
        """Orders can wait at crossing prices during a halt, so only a trading stock is checked"""
        if self.book.is_crossed and not self.halt_state.halted:
            self.book.mark_stale(StaleReason.CROSSED_BOOK)
