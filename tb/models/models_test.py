# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Unit tests for the reference models of the blocks after pkt_filter"""

import random
import struct
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))

from book_model import SET_BITS, Book, StaleReason, set_indexes
from day_to_packets import FEED_IP, FEED_PORT, ethernet_frame, mold_packet
from itch import BookOperation, HaltState, Kind, decode_operation, split_messages
from mold_rx_model import MoldRx
from pipeline_model import FeedSettings, Pipeline
from trigger_model import (ORDER_FRAME_BYTES, OrderAddresses, OrderFrame, StartPoint,
                           TriggerSettings, build_order_frame, ones_complement_sum)

STOCK_NUMBER = 7
OTHER_STOCK_NUMBER = 8
WINDOW_BASE = 3_000_000
# The middle of the price window
BID_PRICE = WINDOW_BASE + 2000 * 100
CENT = 100


def itch_header(message_type: bytes, stock_number: int = STOCK_NUMBER) -> bytes:
    return struct.pack("!cHH6s", message_type, stock_number, 0, bytes(6))


def add_message(reference, price, side=b"B", shares=100, stock_number=STOCK_NUMBER,
                message_type=b"A"):
    firm = b"FIRM" if message_type == b"F" else b""
    return (itch_header(message_type, stock_number)
            + struct.pack("!QcI8sI", reference, side, shares, b"SPY     ", price) + firm)


def reduce_message(message_type, reference, shares):
    unused_bytes = {b"E": 8, b"C": 13, b"X": 0}[message_type]
    return itch_header(message_type) + struct.pack("!QI", reference, shares) + bytes(unused_bytes)


def delete_message(reference):
    return itch_header(b"D") + struct.pack("!Q", reference)


def replace_message(reference, new_reference, shares, price):
    return itch_header(b"U") + struct.pack("!QQII", reference, new_reference, shares, price)


def halt_message(state):
    return itch_header(b"H") + b"SPY     " + state + bytes(5)


def operational_halt_message(market, action):
    return itch_header(b"h") + b"SPY     " + market + action


def feed_frame(sequence, messages, tagged=True):
    return ethernet_frame(mold_packet(sequence, messages), tagged)


def armed_pipeline(start_point=StartPoint.SHARES, **trigger_settings):
    """Return a pipeline whose book has one bid and one ask, expecting sequence number 3"""
    settings = FeedSettings(FEED_IP, FEED_PORT, STOCK_NUMBER, WINDOW_BASE,
                            TriggerSettings(start_point=start_point, **trigger_settings))
    pipeline = Pipeline(settings)
    pipeline.receive_frame(feed_frame(1, [add_message(1, BID_PRICE),
                                          add_message(2, BID_PRICE + 2 * CENT, side=b"S")]))
    pipeline.trigger.armed = True
    return pipeline


def header(sequence, count, session=b"SESSION001"):
    return struct.pack("!10sQH", session, sequence, count)


def test_mold_accepts_any_first_number_then_counts_messages():
    mold_rx = MoldRx()
    assert mold_rx.check_packet(header(500, 3), True).forwarded
    verdict = mold_rx.check_packet(header(503, 1), True)
    assert verdict.forwarded and not verdict.gap
    assert mold_rx.expected_sequence == 504


@pytest.mark.parametrize("count, message_count", [(4, 4), (0, 0), (0xFFFF, 0)])
def test_mold_reports_a_gap_once(count, message_count):
    mold_rx = MoldRx()
    mold_rx.check_packet(header(1, 1), True)
    verdict = mold_rx.check_packet(header(5, count), True)
    assert (verdict.gap, verdict.lost_messages) == (True, 3)
    assert verdict.message_count == message_count
    assert verdict.end_of_session == (count == 0xFFFF)
    assert not mold_rx.check_packet(header(5 + message_count, 1), True).gap


@pytest.mark.parametrize("sequence, count, repeat, seq_error", [
    (10, 5, True, False), (12, 3, True, False), (12, 4, False, True), (12, 0, True, False)])
def test_mold_does_not_forward_old_messages(sequence, count, repeat, seq_error):
    mold_rx = MoldRx()
    mold_rx.check_packet(header(10, 5), True)
    verdict = mold_rx.check_packet(header(sequence, count), True)
    assert (verdict.forwarded, verdict.repeat, verdict.seq_error) == (False, repeat, seq_error)
    assert mold_rx.expected_sequence == 15


def test_mold_rejects_another_session_and_a_short_header():
    mold_rx = MoldRx()
    mold_rx.check_packet(header(1, 1), True)
    assert mold_rx.check_packet(header(2, 1, b"SESSION002"), True).seq_error
    assert mold_rx.check_packet(header(2, 1)[:19], True).seq_error
    assert mold_rx.expected_sequence == 2


def test_mold_state_ignores_a_corrupted_packet():
    mold_rx = MoldRx()
    mold_rx.check_packet(header(9, 9), False)
    assert mold_rx.session is None
    mold_rx.check_packet(header(1, 1), True)
    mold_rx.check_packet(header(2, 1), False)
    assert mold_rx.expected_sequence == 2


def test_messages_split_at_every_byte_position():
    messages = [delete_message(reference) for reference in range(1, 9)]
    split, malformed = split_messages(mold_packet(1, messages), len(messages))
    assert not malformed
    assert [message.data for message in split] == messages
    assert {message.first_byte % 8 for message in split} == set(range(8))


def test_malformed_packets_keep_only_the_whole_messages():
    packet = mold_packet(1, [delete_message(1), delete_message(2)])
    assert split_messages(packet, 2)[1] is False
    for cut_packet, count in ((packet[:-1], 2), (packet, 3)):
        messages, malformed = split_messages(cut_packet, count)
        assert malformed and len(messages) == count - 1
    assert split_messages(mold_packet(1, [bytes(10)]), 1) == ([], True)


def test_decode_reads_every_field():
    reference, new_reference = 0x0102030405060708, 0x1112131415161718
    shares, price = 0x21222324, 0x31323334
    assert decode_operation(add_message(reference, price, b"S", shares, message_type=b"F")) == (
        BookOperation(Kind.ADD, reference, False, shares, price))
    for message_type in (b"E", b"C", b"X"):
        assert decode_operation(reduce_message(message_type, reference, shares)) == (
            BookOperation(Kind.REDUCE, reference, shares=shares))
    assert decode_operation(delete_message(reference)) == BookOperation(Kind.DELETE, reference)
    assert decode_operation(replace_message(reference, new_reference, shares, price)) == (
        BookOperation(Kind.REPLACE, reference, shares=shares, price=price,
                      new_reference=new_reference))
    assert decode_operation(halt_message(b"T")) is None


def test_the_two_kinds_of_halt_are_independent():
    halt_state = HaltState()
    for message, halted in ((operational_halt_message(b"B", b"H"), False),
                            (operational_halt_message(b"Q", b"H"), True),
                            (halt_message(b"T"), True),
                            (operational_halt_message(b"X", b"T"), True),
                            (halt_message(b"H"), True),
                            (operational_halt_message(b"Q", b"T"), True),
                            (halt_message(b"T"), False)):
        halt_state.apply(message)
        assert halt_state.halted == halted


def test_book_matches_a_simple_search_over_random_operations():
    rng = random.Random(2026)
    book = Book(WINDOW_BASE)
    live = {}
    for reference in range(1, 5001):
        action = rng.choice(("add", "add", "reduce", "delete", "replace"))
        if action == "add" or not live:
            is_buy = rng.random() < 0.5
            price = BID_PRICE + rng.randrange(40) * CENT * (-1 if is_buy else 1)
            shares = rng.randrange(1, 500)
            live[reference] = [is_buy, price, shares]
            book.apply(BookOperation(Kind.ADD, reference, is_buy, shares, price))
        else:
            old_reference = rng.choice(list(live))
            order = live[old_reference]
            if action == "reduce":
                shares = rng.randrange(1, order[2] + 1)
                order[2] -= shares
                if order[2] == 0:
                    del live[old_reference]
                book.apply(BookOperation(Kind.REDUCE, old_reference, shares=shares))
            else:
                del live[old_reference]
                if action == "delete":
                    book.apply(BookOperation(Kind.DELETE, old_reference))
                else:
                    live[reference] = [order[0], order[1], 50]
                    book.apply(BookOperation(Kind.REPLACE, old_reference, shares=50,
                                             price=order[1], new_reference=reference))
        assert book.best_bid == max((price for is_buy, price, _ in live.values() if is_buy),
                                    default=None)
        assert book.best_ask == min((price for is_buy, price, _ in live.values() if not is_buy),
                                    default=None)
    assert not book.is_stale
    assert sum(sum(fills) for fills in book.set_fill) + book.overflow_fill == len(live)


@pytest.mark.parametrize("operation, reason", [
    (BookOperation(Kind.DELETE, 99), StaleReason.UNKNOWN_ORDER),
    (BookOperation(Kind.REDUCE, 1, shares=101), StaleReason.TOO_MANY_SHARES),
    (BookOperation(Kind.ADD, 1, True, 1, BID_PRICE), StaleReason.REUSED_REFERENCE),
    (BookOperation(Kind.ADD, 2, True, 1, WINDOW_BASE + 4096 * CENT), StaleReason.OUTSIDE_WINDOW),
    (BookOperation(Kind.ADD, 2, False, 1, WINDOW_BASE - CENT), StaleReason.OUTSIDE_WINDOW),
    (BookOperation(Kind.ADD, 2, True, 1, WINDOW_BASE + 4032 * CENT),
     StaleReason.NEAR_WINDOW_EDGE)])
def test_book_becomes_stale(operation, reason):
    book = Book(WINDOW_BASE)
    book.apply(BookOperation(Kind.ADD, 1, True, 100, BID_PRICE))
    assert not book.is_stale
    book.apply(operation)
    assert book.stale_reasons == {reason}


def test_the_two_sets_of_an_order_are_independent():
    """If they were related, orders that collide in one bank would also collide in the other"""
    # Orders in the 2019-12-30 file use 29 bits. Each bit of a reference flips fixed index bits
    flipped_bits = [first_set | second_set << SET_BITS
                    for first_set, second_set in (set_indexes(1 << bit) for bit in range(29))]
    independent_count = 0
    while flipped_bits:
        pattern = flipped_bits.pop()
        if pattern:
            independent_count += 1
            lowest_bit = pattern & -pattern
            flipped_bits = [other ^ pattern if other & lowest_bit else other
                            for other in flipped_bits]
    assert independent_count == 2 * SET_BITS


def test_book_remembers_far_orders_without_a_level():
    book = Book(WINDOW_BASE)
    book.apply(BookOperation(Kind.ADD, 1, True, 100, WINDOW_BASE - CENT))
    book.apply(BookOperation(Kind.ADD, 2, False, 100, BID_PRICE + 1))
    assert (book.best_bid, book.best_ask, len(book.orders)) == (None, None, 2)
    book.apply(BookOperation(Kind.DELETE, 1))
    assert not book.is_stale


@pytest.mark.parametrize("price_step, side, shares, starts, committed", [
    (CENT, b"B", 100, True, True),
    (5000, b"B", 100, True, True),
    (5000 + CENT, b"B", 100, True, False),
    (0, b"B", 100, True, False),
    (CENT, b"B", 99, False, False),
    (CENT, b"S", 100, False, False)])
def test_trigger_conditions(price_step, side, shares, starts, committed):
    pipeline = armed_pipeline()
    orders = pipeline.receive_frame(feed_frame(3, [add_message(3, BID_PRICE + price_step, side,
                                                               shares)]))
    assert [order.committed for order in orders] == ([committed] if starts else [])


@pytest.mark.parametrize("start_point, expected_commits", [
    (StartPoint.STOCK, [False, False, True]), (StartPoint.SHARES, [False, True]),
    (StartPoint.PRICE, [True])])
def test_start_points_differ_only_in_discarded_frames(start_point, expected_commits):
    pipeline = armed_pipeline(start_point)
    orders = pipeline.receive_frame(feed_frame(3, [
        add_message(3, BID_PRICE + CENT, side=b"S"), add_message(4, BID_PRICE - CENT),
        add_message(5, BID_PRICE + CENT)]))
    assert [order.committed for order in orders] == expected_commits


def test_nothing_is_sent_when_blocked():
    trigger_frame = feed_frame(3, [add_message(3, BID_PRICE + CENT)])

    pipeline = armed_pipeline()
    pipeline.trigger.armed = False
    assert pipeline.receive_frame(trigger_frame) == []

    pipeline = armed_pipeline()
    pipeline.trigger.kill_switch = True
    assert pipeline.receive_frame(trigger_frame) == []

    pipeline = armed_pipeline()
    pipeline.receive_frame(feed_frame(3, [halt_message(b"H")]))
    assert pipeline.receive_frame(feed_frame(4, [add_message(3, BID_PRICE + CENT)])) == []
    pipeline.receive_frame(feed_frame(5, [halt_message(b"T")]))
    assert len(pipeline.receive_frame(feed_frame(6, [add_message(4, BID_PRICE + 2 * CENT)]))) == 1

    pipeline = armed_pipeline(maximum_order_shares=99)
    assert [order.committed for order in pipeline.receive_frame(trigger_frame)] == [False]


def test_replace_and_other_stocks_never_trigger():
    pipeline = armed_pipeline(StartPoint.STOCK)
    assert pipeline.receive_frame(feed_frame(3, [
        replace_message(1, 3, 100, BID_PRICE + CENT),
        add_message(4, BID_PRICE + 2 * CENT, stock_number=OTHER_STOCK_NUMBER)])) == []
    assert pipeline.book.best_bid == BID_PRICE + CENT


def test_rate_limit_counts_discarded_frames_and_restarts_each_second():
    pipeline = armed_pipeline(maximum_frames_per_second=2)
    discarded = [add_message(reference, BID_PRICE) for reference in range(3, 6)]
    assert len(pipeline.receive_frame(feed_frame(3, discarded))) == 2
    assert pipeline.trigger.rate_blocked == 1
    better_bid = feed_frame(6, [add_message(6, BID_PRICE + CENT)])
    assert len(pipeline.receive_frame(better_bid, second=1)) == 1


def test_total_shares_count_only_committed_orders_and_stop_every_frame():
    pipeline = armed_pipeline(maximum_total_shares=299)
    messages = [add_message(3, BID_PRICE), add_message(4, BID_PRICE + CENT),
                add_message(5, BID_PRICE + CENT + 1), add_message(6, BID_PRICE + CENT + 2)]
    assert [order.committed for order in pipeline.receive_frame(feed_frame(3, messages))
            ] == [False, True, True]
    assert (pipeline.trigger.committed_shares, pipeline.trigger.total_blocked) == (200, 1)


@pytest.mark.parametrize("price_step, reasons", [
    (CENT, set()), (2 * CENT, {StaleReason.CROSSED_BOOK}), (3 * CENT, {StaleReason.CROSSED_BOOK})])
def test_a_crossed_book_is_stale(price_step, reasons):
    pipeline = armed_pipeline()
    pipeline.receive_frame(feed_frame(3, [add_message(3, BID_PRICE + price_step)]))
    assert pipeline.book.stale_reasons == reasons


def test_prices_may_cross_during_a_halt_but_not_after_it():
    pipeline = armed_pipeline()
    pipeline.receive_frame(feed_frame(3, [halt_message(b"H"),
                                          add_message(3, BID_PRICE + 5 * CENT)]))
    assert not pipeline.book.is_stale
    pipeline.receive_frame(feed_frame(5, [halt_message(b"T")]))
    assert pipeline.book.stale_reasons == {StaleReason.CROSSED_BOOK}


def test_no_orders_from_a_gap_or_after_it():
    pipeline = armed_pipeline()
    assert pipeline.receive_frame(feed_frame(4, [add_message(3, BID_PRICE + CENT)])) == []
    assert pipeline.book.stale_reasons == {StaleReason.SEQUENCE_GAP}
    assert pipeline.receive_frame(feed_frame(5, [add_message(4, BID_PRICE + 2 * CENT)])) == []


def test_a_repeated_packet_changes_nothing():
    pipeline = armed_pipeline()
    assert pipeline.receive_frame(feed_frame(1, [add_message(1, BID_PRICE),
                                                 add_message(2, BID_PRICE, b"S")])) == []
    assert not pipeline.book.is_stale
    assert len(pipeline.book.orders) == 2


@pytest.mark.parametrize("tagged", [False, True])
def test_a_corrupted_single_message_packet_never_commits(tagged):
    pipeline = armed_pipeline()
    orders = pipeline.receive_frame(feed_frame(3, [add_message(3, BID_PRICE + CENT)], tagged),
                                    is_good=False)
    assert [order.committed for order in orders] == [False]
    assert pipeline.counters["escaped"] == 0
    assert pipeline.book.stale_reasons == {StaleReason.BAD_PACKET}


def test_an_order_can_escape_from_a_longer_corrupted_packet():
    pipeline = armed_pipeline()
    messages = [add_message(3, BID_PRICE + CENT), delete_message(1)]
    assert [order.committed for order in pipeline.receive_frame(feed_frame(3, messages), False)
            ] == [True]
    assert pipeline.counters["escaped"] == 1


def test_wrong_length_makes_the_book_stale():
    pipeline = armed_pipeline()
    pipeline.receive_frame(feed_frame(3, [delete_message(1) + b"\x00"]))
    assert pipeline.book.stale_reasons == {StaleReason.WRONG_LENGTH}


def test_order_frame_bytes():
    addresses = OrderAddresses()
    committed = build_order_frame(OrderFrame(True, 0x01020304, 100, 5, 6), addresses)
    discarded = build_order_frame(OrderFrame(False, 0x01020304, 100, 5, 6), addresses)
    assert len(committed) == len(discarded) == ORDER_FRAME_BYTES
    assert committed[30:34] == bytes((192, 168, 10, 2))
    assert discarded[30:34] == bytes((172, 16, 30, 154))
    # Only the address may differ, because the rest has already been sent when it is picked
    assert committed[:30] + committed[34:] == discarded[:30] + discarded[34:]
    assert ones_complement_sum(committed[14:34]) == 0xFFFF
    assert int.from_bytes(committed[16:18], "big") == ORDER_FRAME_BYTES - 14
    assert int.from_bytes(committed[38:40], "big") == ORDER_FRAME_BYTES - 34
    assert committed[42:] == b"OB" + struct.pack("!IIII", 0x01020304, 100, 5, 6)
