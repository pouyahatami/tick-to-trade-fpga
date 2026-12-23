# SPDX-FileCopyrightText: 2026 Pouya Hatami
# SPDX-License-Identifier: Apache-2.0

"""Unit tests for the hdr_check reference model, using frames packed field by field"""

import ipaddress
import struct

import pytest

from hdr_check_model import Reason, check_frame

FEED_IP = "233.54.12.111"
FEED_PORT = 26477

# The multicast MAC address that IPv4 maps 233.54.12.111 to
FEED_MAC = bytes.fromhex("01005e360c6f")
SOURCE_MAC = bytes.fromhex("020000000001")

# Each bit the filter checks, as {byte offset: mask}. Flipping any other header bit keeps a match
CHECKED_BITS = {
    12: 0xFF, 13: 0xFF,                      # EtherType
    14: 0xFF,                                # version and header length
    20: 0x3F, 21: 0xFF,                      # more-fragments bit and fragment offset
    23: 0xFF,                                # protocol
    30: 0xFF, 31: 0xFF, 32: 0xFF, 33: 0xFF,  # destination IP
    36: 0xFF, 37: 0xFF,                      # destination port
}


def build_frame(ethertype=0x0800, version_length=0x45, flags_fragment=0x0000, protocol=17,
                source_ip="10.0.0.1", destination_ip=FEED_IP, source_port=5000,
                destination_port=FEED_PORT, payload=bytes(20)):
    """Pack an Ethernet, IPv4 and UDP frame from its header fields, without an FCS"""
    ip_options = bytes(4 * max(0, (version_length & 0x0F) - 5))
    udp_length = 8 + len(payload)
    ip_total_length = 20 + len(ip_options) + udp_length

    ethernet_header = struct.pack("!6s6sH", FEED_MAC, SOURCE_MAC, ethertype)
    ip_header = struct.pack("!BBHHHBBH4s4s", version_length, 0, ip_total_length, 1,
                            flags_fragment, 64, protocol, 0,
                            ipaddress.IPv4Address(source_ip).packed,
                            ipaddress.IPv4Address(destination_ip).packed)
    udp_header = struct.pack("!HHHH", source_port, destination_port, udp_length, 0)
    return ethernet_header + ip_header + ip_options + udp_header + payload


def test_good_frame_is_kept():
    verdict = check_frame(build_frame(), FEED_IP, FEED_PORT)
    assert verdict.keep
    assert verdict.reason == Reason.MATCH


def test_dont_fragment_bit_is_allowed():
    verdict = check_frame(build_frame(flags_fragment=0x4000), FEED_IP, FEED_PORT)
    assert verdict.keep


WRONG_FIELD_CASES = [
    ("ARP", dict(ethertype=0x0806), Reason.ETHERTYPE),
    ("IPv6", dict(ethertype=0x86DD), Reason.ETHERTYPE),
    ("VLAN tag", dict(ethertype=0x8100), Reason.ETHERTYPE),
    ("IP options", dict(version_length=0x46), Reason.VERSION_LENGTH),
    ("version 6 in an IPv4 frame", dict(version_length=0x65), Reason.VERSION_LENGTH),
    ("first fragment", dict(flags_fragment=0x2000), Reason.FRAGMENT),
    ("later fragment", dict(flags_fragment=0x00B9), Reason.FRAGMENT),
    ("TCP", dict(protocol=6), Reason.PROTOCOL),
    ("ICMP", dict(protocol=1), Reason.PROTOCOL),
    ("IP first byte wrong", dict(destination_ip="234.54.12.111"), Reason.DESTINATION_IP),
    ("IP last byte wrong", dict(destination_ip="233.54.12.112"), Reason.DESTINATION_IP),
    ("IP byte-swapped", dict(destination_ip="111.12.54.233"), Reason.DESTINATION_IP),
    ("feed IP as source only", dict(source_ip=FEED_IP, destination_ip="10.0.0.2"),
     Reason.DESTINATION_IP),
    ("port wrong", dict(destination_port=FEED_PORT + 1), Reason.DESTINATION_PORT),
    ("port byte-swapped", dict(destination_port=0x6D67), Reason.DESTINATION_PORT),
    ("feed port as source only", dict(source_port=FEED_PORT, destination_port=5000),
     Reason.DESTINATION_PORT),
]


@pytest.mark.parametrize("case_name, field_values, expected_reason", WRONG_FIELD_CASES,
                         ids=[case[0] for case in WRONG_FIELD_CASES])
def test_one_wrong_field_is_dropped(case_name, field_values, expected_reason):
    verdict = check_frame(build_frame(**field_values), FEED_IP, FEED_PORT)
    assert not verdict.keep
    assert verdict.reason == expected_reason


def test_first_wrong_field_in_wire_order_is_reported():
    frame = build_frame(protocol=6, destination_port=FEED_PORT + 1)
    assert check_frame(frame, FEED_IP, FEED_PORT).reason == Reason.PROTOCOL


def test_every_cut_length():
    good_frame = build_frame()
    for frame_length in range(len(good_frame) + 1):
        verdict = check_frame(good_frame[:frame_length], FEED_IP, FEED_PORT)
        # The port ends at byte 37, so a frame of 38 bytes or more can match
        if frame_length >= 38:
            assert verdict.reason == Reason.MATCH, f"length {frame_length}"
        else:
            assert verdict.reason == Reason.TOO_SHORT, f"length {frame_length}"


def test_cut_frame_reports_a_wrong_field_that_did_arrive():
    arp_frame = build_frame(ethertype=0x0806)[:20]
    assert check_frame(arp_frame, FEED_IP, FEED_PORT).reason == Reason.ETHERTYPE


def test_every_single_bit_flip_in_the_headers():
    good_frame = build_frame()
    for byte_offset in range(42):
        for bit in range(8):
            flipped_frame = bytearray(good_frame)
            flipped_frame[byte_offset] ^= 1 << bit
            verdict = check_frame(bytes(flipped_frame), FEED_IP, FEED_PORT)
            bit_is_checked = bool(CHECKED_BITS.get(byte_offset, 0) & (1 << bit))
            assert verdict.keep != bit_is_checked, f"byte {byte_offset} bit {bit}"


def test_invalid_feed_config_is_rejected():
    with pytest.raises(ValueError):
        check_frame(build_frame(), FEED_IP, 70000)
    with pytest.raises(ValueError):
        check_frame(build_frame(), "233.54.12", FEED_PORT)
