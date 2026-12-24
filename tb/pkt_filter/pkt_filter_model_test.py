# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Unit tests for the pkt_filter reference model, using frames packed field by field"""

import ipaddress
import struct
from pathlib import Path

import pytest

from pkt_filter_model import Reason, check_frame

FEED_IP = "233.54.12.111"
FEED_PORT = 26477

# The multicast MAC address that IPv4 maps 233.54.12.111 to
FEED_MAC = bytes.fromhex("01005e360c6f")
SOURCE_MAC = bytes.fromhex("020000000001")

# VLAN tags as (marker, tag number) pairs. Recorded NASDAQ packets carry tag number 141
NO_TAG = ()
ONE_TAG = ((0x8100, 141),)
TWO_TAGS = ((0x8100, 141), (0x8100, 200))

LAYOUTS = {"untagged": NO_TAG, "one VLAN tag": ONE_TAG}

# Each bit the filter checks in an untagged frame, as {byte offset: mask}
UNTAGGED_CHECKED_BITS = {
    12: 0xFF, 13: 0xFF,                      # EtherType
    14: 0xFF,                                # version and header length
    20: 0x3F, 21: 0xFF,                      # more-fragments bit and fragment offset
    23: 0xFF,                                # protocol
    30: 0xFF, 31: 0xFF, 32: 0xFF, 33: 0xFF,  # destination IP
    36: 0xFF, 37: 0xFF,                      # destination port
}

# A tag adds the VLAN marker at bytes 12 to 13 and moves every field 4 bytes later
TAGGED_CHECKED_BITS = {12: 0xFF, 13: 0xFF} | {
    byte_offset + 4: mask for byte_offset, mask in UNTAGGED_CHECKED_BITS.items()}

CHECKED_BITS = {"untagged": UNTAGGED_CHECKED_BITS, "one VLAN tag": TAGGED_CHECKED_BITS}

# Shortest frame that can match: it must reach the last byte of the destination port
FIRST_MATCHING_LENGTH = {"untagged": 38, "one VLAN tag": 42}

# Ethernet, IPv4 and UDP headers together
HEADER_BYTES = {"untagged": 42, "one VLAN tag": 46}

REPO_ROOT = Path(__file__).resolve().parents[2]
CAPTURE_PATH = REPO_ROOT / "build" / "captures" / "MessageSequence.pcap"
CAPTURE_URL = ("https://raw.githubusercontent.com/Open-Markets-Initiative/omi-data-packets/main/"
               "Nasdaq/NsmEquities.TotalView.Itch.v5.0.2017/MessageSequence.pcap")
CAPTURE_PACKET_COUNT = 36
PCAP_LINKTYPE_ETHERNET = 1


def build_frame(vlan_tags=NO_TAG, ethertype=0x0800, version_length=0x45, flags_fragment=0x0000,
                protocol=17, source_ip="10.0.0.1", destination_ip=FEED_IP, source_port=5000,
                destination_port=FEED_PORT, payload=bytes(20)):
    """Pack an Ethernet, IPv4 and UDP frame from its header fields, without an FCS"""
    ip_options = bytes(4 * max(0, (version_length & 0x0F) - 5))
    udp_length = 8 + len(payload)
    ip_total_length = 20 + len(ip_options) + udp_length

    tag_bytes = b"".join(struct.pack("!HH", marker, tag_number)
                         for marker, tag_number in vlan_tags)
    ethernet_header = (struct.pack("!6s6s", FEED_MAC, SOURCE_MAC) + tag_bytes
                       + struct.pack("!H", ethertype))
    ip_header = struct.pack("!BBHHHBBH4s4s", version_length, 0, ip_total_length, 1,
                            flags_fragment, 64, protocol, 0,
                            ipaddress.IPv4Address(source_ip).packed,
                            ipaddress.IPv4Address(destination_ip).packed)
    udp_header = struct.pack("!HHHH", source_port, destination_port, udp_length, 0)
    return ethernet_header + ip_header + ip_options + udp_header + payload


@pytest.mark.parametrize("layout", LAYOUTS)
def test_good_frame_is_kept(layout):
    verdict = check_frame(build_frame(vlan_tags=LAYOUTS[layout]), FEED_IP, FEED_PORT)
    assert verdict.keep
    assert verdict.reason == Reason.MATCH
    assert verdict.has_vlan_tag == (layout == "one VLAN tag")


@pytest.mark.parametrize("layout", LAYOUTS)
def test_dont_fragment_bit_is_allowed(layout):
    frame = build_frame(vlan_tags=LAYOUTS[layout], flags_fragment=0x4000)
    assert check_frame(frame, FEED_IP, FEED_PORT).keep


WRONG_FIELD_CASES = [
    ("ARP", dict(ethertype=0x0806), Reason.ETHERTYPE),
    ("IPv6", dict(ethertype=0x86DD), Reason.ETHERTYPE),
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


@pytest.mark.parametrize("layout", LAYOUTS)
@pytest.mark.parametrize("case_name, field_values, expected_reason", WRONG_FIELD_CASES,
                         ids=[case[0] for case in WRONG_FIELD_CASES])
def test_one_wrong_field_is_dropped(layout, case_name, field_values, expected_reason):
    frame = build_frame(vlan_tags=LAYOUTS[layout], **field_values)
    verdict = check_frame(frame, FEED_IP, FEED_PORT)
    assert not verdict.keep
    assert verdict.reason == expected_reason


def test_tag_number_is_ignored():
    for tag_number in (0x0000, 141, 0x0FFF, 0xFFFF):
        frame = build_frame(vlan_tags=((0x8100, tag_number),))
        assert check_frame(frame, FEED_IP, FEED_PORT).keep, f"tag number {tag_number:#06x}"


def test_two_vlan_tags_are_dropped():
    verdict = check_frame(build_frame(vlan_tags=TWO_TAGS), FEED_IP, FEED_PORT)
    assert not verdict.keep
    # The second tag's marker sits where the EtherType of a one-tag frame would be
    assert verdict.reason == Reason.ETHERTYPE
    assert verdict.has_vlan_tag


@pytest.mark.parametrize("marker", [0x88A8, 0x9100], ids=["802.1ad 0x88A8", "old QinQ 0x9100"])
def test_other_tag_markers_are_dropped(marker):
    verdict = check_frame(build_frame(vlan_tags=((marker, 141),)), FEED_IP, FEED_PORT)
    assert verdict.reason == Reason.ETHERTYPE
    assert not verdict.has_vlan_tag


@pytest.mark.parametrize("layout", LAYOUTS)
def test_first_wrong_field_in_wire_order_is_reported(layout):
    frame = build_frame(vlan_tags=LAYOUTS[layout], protocol=6, destination_port=FEED_PORT + 1)
    assert check_frame(frame, FEED_IP, FEED_PORT).reason == Reason.PROTOCOL


@pytest.mark.parametrize("layout", LAYOUTS)
def test_every_cut_length(layout):
    good_frame = build_frame(vlan_tags=LAYOUTS[layout])
    for frame_length in range(len(good_frame) + 1):
        verdict = check_frame(good_frame[:frame_length], FEED_IP, FEED_PORT)
        if frame_length >= FIRST_MATCHING_LENGTH[layout]:
            assert verdict.reason == Reason.MATCH, f"length {frame_length}"
        else:
            assert verdict.reason == Reason.TOO_SHORT, f"length {frame_length}"
        # The tag is seen as soon as its marker at bytes 12 to 13 has arrived
        tag_has_arrived = layout == "one VLAN tag" and frame_length >= 14
        assert verdict.has_vlan_tag == tag_has_arrived, f"length {frame_length}"


def test_cut_frame_reports_a_wrong_field_that_did_arrive():
    arp_frame = build_frame(ethertype=0x0806)[:20]
    assert check_frame(arp_frame, FEED_IP, FEED_PORT).reason == Reason.ETHERTYPE


@pytest.mark.parametrize("layout", LAYOUTS)
def test_every_single_bit_flip_in_the_headers(layout):
    good_frame = build_frame(vlan_tags=LAYOUTS[layout])
    for byte_offset in range(HEADER_BYTES[layout]):
        for bit in range(8):
            flipped_frame = bytearray(good_frame)
            flipped_frame[byte_offset] ^= 1 << bit
            verdict = check_frame(bytes(flipped_frame), FEED_IP, FEED_PORT)
            bit_is_checked = bool(CHECKED_BITS[layout].get(byte_offset, 0) & (1 << bit))
            assert verdict.keep != bit_is_checked, f"byte {byte_offset} bit {bit}"


def test_invalid_feed_config_is_rejected():
    with pytest.raises(ValueError):
        check_frame(build_frame(), FEED_IP, 70000)
    with pytest.raises(ValueError):
        check_frame(build_frame(), "233.54.12", FEED_PORT)


def test_recorded_nasdaq_packets_are_kept():
    if not CAPTURE_PATH.exists():
        pytest.skip(f"recorded NASDAQ capture not found, so this test did not run. "
                    f"Download {CAPTURE_URL} to {CAPTURE_PATH}")
    scapy_utils = pytest.importorskip("scapy.utils")

    reader = scapy_utils.RawPcapReader(str(CAPTURE_PATH))
    assert reader.linktype == PCAP_LINKTYPE_ETHERNET
    records = list(reader)
    reader.close()

    assert len(records) == CAPTURE_PACKET_COUNT
    for packet_number, (frame, metadata) in enumerate(records, start=1):
        assert metadata.caplen == metadata.wirelen, f"packet {packet_number} was cut short"
        verdict = check_frame(frame, FEED_IP, FEED_PORT)
        assert verdict.reason == Reason.MATCH, f"packet {packet_number}: {verdict.reason.name}"
        assert verdict.has_vlan_tag, f"packet {packet_number} has no VLAN tag"
