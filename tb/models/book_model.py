# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of order_book: every live order of one stock and its best bid and ask"""

from dataclasses import dataclass
from enum import Enum

from itch import BookOperation, Kind

# Prices are in units of $0.0001, so one cent is 100
PRICE_UNITS_PER_LEVEL = 100
LEVEL_COUNT = 4096
EDGE_LEVELS = 64

SET_BITS = 11
SETS_PER_BANK = 1 << SET_BITS
WAYS_PER_SET = 2
OVERFLOW_ENTRIES = 16
OVERFLOW_BANK = 2


class StaleReason(Enum):
    """Why the book can no longer be trusted"""

    SEQUENCE_GAP = "messages were lost"
    SEQUENCE_ERROR = "a packet's sequence number, session or header was wrong"
    BAD_PACKET = "a packet had a wrong checksum"
    MALFORMED_PACKET = "a message ran past the end of its packet"
    WRONG_LENGTH = "a message had the wrong length for its type"
    UNKNOWN_ORDER = "a message named an order that is not in the book"
    TOO_MANY_SHARES = "more shares were removed than the order had"
    REUSED_REFERENCE = "an add reused the reference of a live order"
    ORDER_TABLE_FULL = "the overflow of the order table filled"
    NEAR_WINDOW_EDGE = "the best price came close to the edge of the price window"
    OUTSIDE_WINDOW = "a buy came in above the price window, or a sell below it"
    CROSSED_BOOK = "the best bid was not below the best ask while the stock was trading"


@dataclass
class Order:
    """One live order"""

    is_buy: bool
    price: int
    shares: int
    # None when the price has no level
    level: int | None
    bank: int


def fold(value: int, step: int) -> int:
    """XOR a reference number down to a set index. A different step gives a different index"""
    index = 0
    while value:
        index ^= value
        value >>= step
    return index & (SETS_PER_BANK - 1)


def set_indexes(reference: int) -> tuple[int, int]:
    """Return the set to try in each of the two banks"""
    return fold(reference, SET_BITS), fold(reference, SET_BITS + 2)


class Book:
    """The order table, the level table and the best prices"""

    def __init__(self, window_base: int) -> None:
        if window_base % PRICE_UNITS_PER_LEVEL:
            raise ValueError("The price window must start on a whole cent")
        self.window_base = window_base
        self.orders: dict[int, Order] = {}
        self.level_shares = {True: [0] * LEVEL_COUNT, False: [0] * LEVEL_COUNT}
        self.best_level: dict[bool, int | None] = {True: None, False: None}
        self.set_fill = ([0] * SETS_PER_BANK, [0] * SETS_PER_BANK)
        self.overflow_fill = 0
        self.peak_overflow_fill = 0
        self.peak_orders = 0
        self.stale_reasons: set[StaleReason] = set()

    @property
    def is_stale(self) -> bool:
        return bool(self.stale_reasons)

    @property
    def best_bid(self) -> int | None:
        return self.level_price(self.best_level[True])

    @property
    def best_ask(self) -> int | None:
        return self.level_price(self.best_level[False])

    @property
    def is_crossed(self) -> bool:
        return (self.best_bid is not None and self.best_ask is not None
                and self.best_bid >= self.best_ask)

    def mark_stale(self, reason: StaleReason) -> None:
        """Record a problem. It lasts until the book is replaced, which models a reset"""
        self.stale_reasons.add(reason)

    def level_price(self, level: int | None) -> int | None:
        """Return the price of a level"""
        return None if level is None else self.window_base + level * PRICE_UNITS_PER_LEVEL

    def level_of(self, price: int) -> int | None:
        """Return the level of a price, or None if it is outside the window or not a whole cent"""
        level, remainder = divmod(price - self.window_base, PRICE_UNITS_PER_LEVEL)
        return level if 0 <= level < LEVEL_COUNT and remainder == 0 else None

    def apply(self, operation: BookOperation) -> None:
        """Make one change to the book"""
        if operation.kind is Kind.ADD:
            self.add_order(operation.reference, operation.is_buy, operation.price,
                           operation.shares)
            return
        order = self.orders.get(operation.reference)
        if order is None:
            self.mark_stale(StaleReason.UNKNOWN_ORDER)
            return
        if operation.kind is Kind.REDUCE:
            if operation.shares > order.shares:
                self.mark_stale(StaleReason.TOO_MANY_SHARES)
            self.remove_shares(operation.reference, min(operation.shares, order.shares))
        else:
            self.remove_shares(operation.reference, order.shares)
        if operation.kind is Kind.REPLACE:
            self.add_order(operation.new_reference, order.is_buy, operation.price,
                           operation.shares)

    def add_order(self, reference: int, is_buy: bool, price: int, shares: int) -> None:
        """Add one order to the order table and to its price level"""
        if reference in self.orders:
            self.mark_stale(StaleReason.REUSED_REFERENCE)
            return
        window_end = self.window_base + LEVEL_COUNT * PRICE_UNITS_PER_LEVEL
        if price >= window_end if is_buy else price < self.window_base:
            self.mark_stale(StaleReason.OUTSIDE_WINDOW)
        level = self.level_of(price)
        self.orders[reference] = Order(is_buy, price, shares, level, self.place(reference))
        self.peak_orders = max(self.peak_orders, len(self.orders))
        if level is None:
            return
        self.level_shares[is_buy][level] += shares
        best = self.best_level[is_buy]
        if best is None or (level > best if is_buy else level < best):
            self.set_best_level(is_buy, level)

    def remove_shares(self, reference: int, shares: int) -> None:
        """Take shares from an order, and drop the order when none are left"""
        order = self.orders[reference]
        order.shares -= shares
        if order.shares == 0:
            del self.orders[reference]
            self.release(reference, order.bank)
        if order.level is None:
            return
        side_shares = self.level_shares[order.is_buy]
        side_shares[order.level] -= shares
        if side_shares[order.level] == 0 and order.level == self.best_level[order.is_buy]:
            step, end = (-1, -1) if order.is_buy else (1, LEVEL_COUNT)
            self.set_best_level(order.is_buy, next(
                (level for level in range(order.level, end, step) if side_shares[level]), None))

    def set_best_level(self, is_buy: bool, level: int | None) -> None:
        """Move the best price of one side, and check how close it is to the window's edge"""
        self.best_level[is_buy] = level
        if level is not None and not EDGE_LEVELS <= level < LEVEL_COUNT - EDGE_LEVELS:
            self.mark_stale(StaleReason.NEAR_WINDOW_EDGE)

    def place(self, reference: int) -> int:
        """Pick the bank whose set is emptier, or the overflow, and return which one it was"""
        first_set, second_set = set_indexes(reference)
        fills = (self.set_fill[0][first_set], self.set_fill[1][second_set])
        bank = 0 if fills[0] <= fills[1] else 1
        if fills[bank] < WAYS_PER_SET:
            self.set_fill[bank][(first_set, second_set)[bank]] += 1
            return bank
        self.overflow_fill += 1
        self.peak_overflow_fill = max(self.peak_overflow_fill, self.overflow_fill)
        if self.overflow_fill >= OVERFLOW_ENTRIES:
            self.mark_stale(StaleReason.ORDER_TABLE_FULL)
        return OVERFLOW_BANK

    def release(self, reference: int, bank: int) -> None:
        """Free the table entry of an order that is gone"""
        if bank == OVERFLOW_BANK:
            self.overflow_fill -= 1
        else:
            self.set_fill[bank][set_indexes(reference)[bank]] -= 1
