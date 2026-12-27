# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Unit tests for the words and verdict positions that make_test_vectors gives the testbench"""

import pytest

from make_test_packets import FEED_IP, FEED_PORT
from make_test_vectors import bus_words, good_frame, packet_set_text, verdict_word


def test_first_byte_is_in_the_low_bits_of_the_word():
    frame = good_frame(FEED_IP, FEED_PORT, tagged=False)
    tdata, tkeep = bus_words(frame, FEED_IP, FEED_PORT)[1]
    # Bytes 12 to 13 hold 08 00, so the EtherType looks byte-swapped on the bus
    assert (tdata >> 32) & 0xFFFF == 0x0008
    assert tkeep == 0xFF


@pytest.mark.parametrize("length, tagged, expected_word", [
    (8, False, 0), (9, False, 1), (32, False, 3), (33, False, 4), (38, False, 4), (90, False, 4),
    (40, True, 4), (41, True, 5), (42, True, 5), (90, True, 5),
])
def test_verdict_is_on_the_port_word_or_the_last_word(length, tagged, expected_word):
    assert verdict_word(bytes(length), tagged) == expected_word


@pytest.mark.parametrize("tagged, length", [(False, 37), (True, 41)])
def test_cut_off_packet_has_the_missing_port_byte_in_an_unused_position(tagged, length):
    frame = good_frame(FEED_IP, FEED_PORT, tagged)
    tdata, tkeep = bus_words(frame[:length], FEED_IP, FEED_PORT)[-1]
    missing_byte = length % 8
    assert (tdata >> (8 * missing_byte)) & 0xFF == FEED_PORT & 0xFF
    assert not (tkeep >> missing_byte) & 1


def test_packet_set_layout():
    text = packet_set_text([("a name", good_frame(FEED_IP, FEED_PORT, True)[:42])],
                           FEED_IP, FEED_PORT)
    lines = text.splitlines()
    assert lines[:4] == ["e9360c6f 676d", "1", "a name", "6 1 1 5"]
    assert lines[-1].endswith(" 03")
    assert len(lines) == 4 + 6
