# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Tests for the program that turns a day file into packets, using a small made-up day"""

import struct

import pytest
from scapy.layers.inet import IP, UDP
from scapy.layers.l2 import Dot1Q, Ether

from day_to_packets import (FEED_IP, FEED_PORT, LARGEST_MESSAGE_BLOCK_BYTES, MARKET_OPEN,
                            convert, ethernet_frame, group_messages, read_pcap)
from pipeline_model import FeedSettings, Pipeline
from pkt_filter_model import check_frame

SECOND = 1_000_000_000
STOCK_NUMBER = 7


def message(message_type, time, body, stock_number=STOCK_NUMBER):
    return struct.pack("!cHH6s", message_type, stock_number, 0, time.to_bytes(6, "big")) + body


def add(time, reference, side, shares, price, stock_number=STOCK_NUMBER):
    return message(b"A", time, struct.pack("!QcI8sI", reference, side, shares, b"SPY     ", price),
                   stock_number)


SMALL_DAY = [
    message(b"S", 1, b"O", 0),
    message(b"R", 2, b"QQQ     " + bytes(20), 6),
    message(b"R", 3, b"SPY     " + bytes(20)),
    add(MARKET_OPEN - 9 * SECOND, 1, b"B", 300, 3_220_000),
    add(MARKET_OPEN - 8 * SECOND, 2, b"S", 200, 3_220_200),
    add(MARKET_OPEN - 7 * SECOND, 3, b"B", 100, 3_219_900),
    message(b"E", MARKET_OPEN - 6 * SECOND, struct.pack("!QIQ", 1, 100, 1)),
    message(b"D", MARKET_OPEN - 5 * SECOND, struct.pack("!Q", 3)),
    message(b"U", MARKET_OPEN - 4 * SECOND, struct.pack("!QQII", 2, 4, 50, 3_220_400)),
    add(MARKET_OPEN, 5, b"B", 100, 3_220_100),
    add(MARKET_OPEN + 500, 6, b"B", 100, 9_000_000, stock_number=6),
    message(b"D", MARKET_OPEN + 5000, struct.pack("!Q", 5)),
    add(MARKET_OPEN + 9 * SECOND, 7, b"B", 100, 3_220_300),
]


@pytest.fixture(name="day_path")
def write_small_day(tmp_path):
    day_path = tmp_path / "small.itch"
    day_path.write_bytes(b"".join(len(data).to_bytes(2, "big") + data for data in SMALL_DAY))
    return day_path


def replay(pcap_path, settings):
    pipeline = Pipeline(FeedSettings(settings["feed_ip"], settings["feed_port"],
                                     settings["stock_number"], settings["window_base"]))
    for _, frame in read_pcap(pcap_path):
        pipeline.receive_frame(frame)
    return pipeline


def test_a_mid_day_start_gives_the_same_book_as_the_whole_day(day_path, tmp_path):
    books = []
    for name, start_time in (("whole", 0), ("from_open", MARKET_OPEN)):
        pcap_path = tmp_path / f"{name}.pcap"
        settings = convert(day_path, pcap_path, "SPY", start_time, MARKET_OPEN + SECOND, 1000,
                           has_vlan_tag=True)
        assert settings["stock_number"] == STOCK_NUMBER
        assert settings["window_base"] == 3_220_200 - 2048 * 100
        book = replay(pcap_path, settings).book
        assert not book.is_stale
        books.append((book.best_bid, book.best_ask, set(book.orders)))
    assert settings["starting_orders"] == 2
    assert settings["messages"] == 2 + 3
    assert books[0] == books[1] == (3_220_000, 3_220_400, {1, 4})


def test_an_unknown_stock_is_reported(day_path, tmp_path):
    with pytest.raises(ValueError, match="IBM is not in the file"):
        convert(day_path, tmp_path / "out.pcap", "IBM", 0, SECOND, 1000, has_vlan_tag=True)


def test_grouping_follows_time_and_size():
    close = [add(time, 1, b"B", 1, 1) for time in (0, 1000, 1001, 5000)]
    assert [len(group) for group in group_messages(close, 1000)] == [2, 1, 1]
    busy = [add(0, reference, b"B", 1, 1) for reference in range(100)]
    groups = list(group_messages(busy, 1000))
    assert [entry for group in groups for entry in group] == busy
    assert [len(group) for group in groups] == [LARGEST_MESSAGE_BLOCK_BYTES // 38] * 2 + [
        100 - 2 * (LARGEST_MESSAGE_BLOCK_BYTES // 38)]


@pytest.mark.parametrize("has_vlan_tag", [False, True])
def test_frames_are_valid_and_pass_the_filter(has_vlan_tag):
    frame = ethernet_frame(b"payload", has_vlan_tag)
    assert check_frame(frame, FEED_IP, FEED_PORT).keep
    parsed = Ether(frame)
    assert parsed.haslayer(Dot1Q) == has_vlan_tag
    assert (parsed[IP].dst, parsed[UDP].dport, bytes(parsed[UDP].payload)) == (
        FEED_IP, FEED_PORT, b"payload")
    sent_checksum = parsed[IP].chksum
    del parsed[IP].chksum
    assert Ether(bytes(parsed))[IP].chksum == sent_checksum
