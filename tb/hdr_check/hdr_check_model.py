# SPDX-FileCopyrightText: 2026 Pouya Hatami
# SPDX-License-Identifier: Apache-2.0

"""Reference model of hdr_check that decides whether one whole frame is kept or dropped"""

import ipaddress
from dataclasses import dataclass
from enum import Enum
from typing import NamedTuple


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


class FieldCheck(NamedTuple):
    """One header field the filter reads, and the value it must hold"""

    reason: Reason
    first_byte: int
    end_byte: int
    mask: int
    required_value: int


def field_checks(feed_ip: str, feed_port: int) -> tuple[FieldCheck, ...]:
    """Return the header checks in the order their bytes arrive on the wire"""
    if not 0 <= feed_port <= 0xFFFF:
        raise ValueError(f"feed_port {feed_port} is not a 16-bit UDP port")
    feed_ip_value = int(ipaddress.IPv4Address(feed_ip))

    # Byte offsets count from the first byte of the destination MAC address
    return (
        FieldCheck(Reason.ETHERTYPE, 12, 14, 0xFFFF, 0x0800),
        FieldCheck(Reason.VERSION_LENGTH, 14, 15, 0xFF, 0x45),
        # Only the more-fragments bit and the fragment offset count, so "don't fragment" is allowed
        FieldCheck(Reason.FRAGMENT, 20, 22, 0x3FFF, 0x0000),
        FieldCheck(Reason.PROTOCOL, 23, 24, 0xFF, 17),
        FieldCheck(Reason.DESTINATION_IP, 30, 34, 0xFFFF_FFFF, feed_ip_value),
        FieldCheck(Reason.DESTINATION_PORT, 36, 38, 0xFFFF, feed_port),
    )


def check_frame(frame: bytes, feed_ip: str, feed_port: int) -> Verdict:
    """Decide keep or drop for one frame, given as the bytes the MAC delivers without its FCS"""
    for check in field_checks(feed_ip, feed_port):
        if len(frame) < check.end_byte:
            return Verdict(keep=False, reason=Reason.TOO_SHORT)
        # Network fields send their most significant byte first, so read them big-endian
        field_value = int.from_bytes(frame[check.first_byte:check.end_byte], "big")
        if field_value & check.mask != check.required_value:
            return Verdict(keep=False, reason=check.reason)
    return Verdict(keep=True, reason=Reason.MATCH)
