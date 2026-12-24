# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of pkt_filter that decides whether one whole frame is kept or dropped"""

import ipaddress
from dataclasses import dataclass
from enum import Enum
from typing import NamedTuple

# Bytes 12 to 13 hold this marker instead of the EtherType when a VLAN tag follows
VLAN_MARKER = 0x8100
VLAN_TAG_BYTES = 4


class Reason(Enum):
    """Why a frame was kept or dropped"""

    MATCH = "IPv4 UDP to the feed address and port"
    TOO_SHORT = "frame ends before the destination port"
    ETHERTYPE = "EtherType is not 0x0800 (IPv4)"
    VERSION_LENGTH = "version and header length byte is not 0x45"
    FRAGMENT = "IPv4 fragment"
    PROTOCOL = "IP protocol is not 17 (UDP)"
    DESTINATION_IP = "destination IP is not the feed address"
    DESTINATION_PORT = "destination UDP port is not the feed port"


@dataclass(frozen=True)
class Verdict:
    """The model's decision for one frame"""

    keep: bool
    reason: Reason
    # True when bytes 12 to 13 hold the VLAN marker
    has_vlan_tag: bool


class FieldRule(NamedTuple):
    """One header field the filter reads, and the value it must hold"""

    reason: Reason
    first_byte: int
    end_byte: int
    checked_bits: int
    required_value: int


def field_rules(feed_ip: str, feed_port: int) -> tuple[FieldRule, ...]:
    """Build the rule table: which bytes to read, which bits count, and what they must equal"""
    if not 0 <= feed_port <= 0xFFFF:
        raise ValueError(f"feed_port {feed_port} is not a 16-bit UDP port")
    feed_ip_value = int(ipaddress.IPv4Address(feed_ip))

    # Positions count from the first byte of the frame, without a VLAN tag, in the order they arrive
    return (
        FieldRule(Reason.ETHERTYPE, 12, 14, 0xFFFF, 0x0800),
        FieldRule(Reason.VERSION_LENGTH, 14, 15, 0xFF, 0x45),
        # The packet must not be a fragment. A set "don't fragment" bit is fine
        FieldRule(Reason.FRAGMENT, 20, 22, 0x3FFF, 0x0000),
        FieldRule(Reason.PROTOCOL, 23, 24, 0xFF, 17),
        FieldRule(Reason.DESTINATION_IP, 30, 34, 0xFFFF_FFFF, feed_ip_value),
        FieldRule(Reason.DESTINATION_PORT, 36, 38, 0xFFFF, feed_port),
    )


def check_frame(frame: bytes, feed_ip: str, feed_port: int) -> Verdict:
    """Check one packet against the rules: keep or drop, why, and whether it has a VLAN tag"""
    # The frame comes without the 4-byte checksum at its end, which the Ethernet block removes
    rules = field_rules(feed_ip, feed_port)
    # Turns it into 2 bytes, biggest byte first: 81 00
    has_vlan_tag = frame[12:14] == VLAN_MARKER.to_bytes(2, "big")
    # One VLAN tag moves every checked field 4 bytes later
    shift = VLAN_TAG_BYTES if has_vlan_tag else 0
    for rule in rules:
        first_byte = rule.first_byte + shift
        end_byte = rule.end_byte + shift
        if len(frame) < end_byte:
            return Verdict(keep=False, reason=Reason.TOO_SHORT, has_vlan_tag=has_vlan_tag)
        # Network fields send their most significant byte first, so read them big-endian
        field_value = int.from_bytes(frame[first_byte:end_byte], "big")
        if field_value & rule.checked_bits != rule.required_value:
            return Verdict(keep=False, reason=rule.reason, has_vlan_tag=has_vlan_tag)
    return Verdict(keep=True, reason=Reason.MATCH, has_vlan_tag=has_vlan_tag)
