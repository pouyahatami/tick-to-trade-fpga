# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Build the pkt_filter test packets with Scapy, save them as a pcap and write a table of them"""

import ipaddress
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from scapy.layers.inet import ICMP, IP, TCP, UDP, IPOption_Router_Alert, fragment
from scapy.layers.inet6 import IPv6
from scapy.layers.l2 import ARP, Dot1Q, Ether
from scapy.packet import Raw
from scapy.utils import RawPcapWriter, rdpcap

from pkt_filter_model import Reason, check_frame

FEED_IP = "233.54.12.111"
FEED_PORT = 26477
SOURCE_MAC = "02:00:00:00:00:01"
SOURCE_IP = "10.0.0.1"
SOURCE_PORT = 5000
UNICAST_DESTINATION_MAC = "02:00:00:00:00:02"

# The VLAN tag number seen on recorded NASDAQ packets. pkt_filter ignores the number
CAPTURE_VLAN_ID = 141

# Ethernet frames shorter than this are padded with zeros by the sender, not counting the
# 4-byte checksum at the end
MINIMUM_FRAME_BYTES = 60

REPO_ROOT = Path(__file__).resolve().parents[2]
OUTPUT_DIRECTORY = REPO_ROOT / "build" / "pkt_filter"
PCAP_PATH = OUTPUT_DIRECTORY / "pkt_filter_packets.pcap"
TABLE_PATH = OUTPUT_DIRECTORY / "pkt_filter_packets.md"

# Capture time of the first packet, 09:30 New York time, so Wireshark shows a sensible date
FIRST_PACKET_TIME = datetime(2026, 12, 23, 14, 30, tzinfo=timezone.utc).timestamp()


@dataclass(frozen=True)
class PacketCase:
    """One test packet, with the verdict a person expects for it"""

    description: str
    frame: bytes
    expected_keep: bool
    expected_reason: Reason
    expected_has_vlan_tag: bool = False


def mac_for(destination_ip: str) -> str:
    """Return the destination MAC a sender would use for this IPv4 address"""
    address = ipaddress.IPv4Address(destination_ip)
    if not address.is_multicast:
        return UNICAST_DESTINATION_MAC
    # IPv4 multicast maps the low 23 bits of the address into 01:00:5e:00:00:00
    low_bits = int(address) & 0x7F_FFFF
    return "01:00:5e:" + ":".join(f"{(low_bits >> shift) & 0xFF:02x}" for shift in (16, 8, 0))


def moldudp64_payload(sequence_number: int) -> bytes:
    """Return a MoldUDP64 packet that carries one ITCH 5.0 start-of-market-hours message"""
    nanoseconds_since_midnight = (9 * 3600 + 30 * 60) * 1_000_000_000
    itch_message = (b"S" + bytes(2) + bytes(2)
                    + nanoseconds_since_midnight.to_bytes(6, "big") + b"Q")
    session = b"TESTSESS01"
    message_count = 1
    return (session + sequence_number.to_bytes(8, "big") + message_count.to_bytes(2, "big")
            + len(itch_message).to_bytes(2, "big") + itch_message)


def pad_to_minimum(frame: bytes) -> bytes:
    """Add the zero padding a sender appends to a short Ethernet frame"""
    return frame + bytes(max(0, MINIMUM_FRAME_BYTES - len(frame)))


# Feed packets may carry one VLAN tag but no IP options, and pkt_filter drops any other layout
def feed_style_udp(destination_ip=FEED_IP, destination_port=FEED_PORT, source_ip=SOURCE_IP,
                   source_port=SOURCE_PORT, ip_flags=0, ip_options=None, extra_payload=b"",
                   vlan_ids=()):
    """Return a Scapy Ethernet, IPv4 and UDP packet shaped like a market-data packet"""
    ethernet = Ether(dst=mac_for(destination_ip), src=SOURCE_MAC)
    for vlan_id in vlan_ids:
        ethernet = ethernet / Dot1Q(vlan=vlan_id)
    ip_layer = IP(src=source_ip, dst=destination_ip, ttl=64, id=1, flags=ip_flags)
    if ip_options:
        ip_layer.options = ip_options
    return (ethernet / ip_layer / UDP(sport=source_port, dport=destination_port)
            / Raw(moldudp64_payload(sequence_number=1) + extra_payload))


def build_cases() -> list[PacketCase]:
    """Return every test packet in the order it is written to the pcap"""
    one_tag = (CAPTURE_VLAN_ID,)
    good_frame = bytes(feed_style_udp())
    tagged_good_frame = bytes(feed_style_udp(vlan_ids=one_tag))

    # A 1,200-byte payload split into 800-byte pieces gives a first fragment and a later one
    fragments = fragment(feed_style_udp(extra_payload=bytes(1200)), fragsize=800)
    tagged_fragments = fragment(feed_style_udp(extra_payload=bytes(1200), vlan_ids=one_tag),
                                fragsize=800)

    arp_request = (Ether(dst="ff:ff:ff:ff:ff:ff", src=SOURCE_MAC)
                   / ARP(op="who-has", hwsrc=SOURCE_MAC, psrc=SOURCE_IP, pdst="10.0.0.2"))
    ipv6_udp = (Ether(dst="33:33:00:00:00:01", src=SOURCE_MAC)
                / IPv6(src="fd00::1", dst="ff0e::1")
                / UDP(sport=SOURCE_PORT, dport=FEED_PORT) / Raw(moldudp64_payload(1)))
    tcp_to_feed = (Ether(dst=mac_for(FEED_IP), src=SOURCE_MAC)
                   / IP(src=SOURCE_IP, dst=FEED_IP, ttl=64, id=1)
                   / TCP(sport=40000, dport=FEED_PORT, flags="S"))
    ping_to_feed = (Ether(dst=mac_for(FEED_IP), src=SOURCE_MAC)
                    / IP(src=SOURCE_IP, dst=FEED_IP, ttl=64, id=1)
                    / ICMP(type="echo-request") / Raw(b"ping"))
    tagged_tcp_to_feed = (Ether(dst=mac_for(FEED_IP), src=SOURCE_MAC)
                          / Dot1Q(vlan=CAPTURE_VLAN_ID)
                          / IP(src=SOURCE_IP, dst=FEED_IP, ttl=64, id=1)
                          / TCP(sport=40000, dport=FEED_PORT, flags="S"))
    # Bytes 14 to 15 hold the tag number, so setting every bit there must not change the answer
    tag_bits_all_set = tagged_good_frame[:14] + b"\xff\xff" + tagged_good_frame[16:]

    keep, drop = True, False
    return [
        PacketCase("UDP to the feed address and port", good_frame, keep, Reason.MATCH),
        PacketCase("Same, with the \"don't fragment\" bit set",
                   bytes(feed_style_udp(ip_flags="DF")), keep, Reason.MATCH),
        PacketCase("ARP request", pad_to_minimum(bytes(arp_request)), drop, Reason.ETHERTYPE),
        PacketCase("IPv6 UDP to port 26477", bytes(ipv6_udp), drop, Reason.ETHERTYPE),
        PacketCase("Feed packet with one VLAN tag", tagged_good_frame, keep, Reason.MATCH,
                   expected_has_vlan_tag=True),
        PacketCase("Feed packet with an IP option (longer IP header)",
                   bytes(feed_style_udp(ip_options=[IPOption_Router_Alert()])),
                   drop, Reason.VERSION_LENGTH),
        PacketCase("TCP to the feed address and port", pad_to_minimum(bytes(tcp_to_feed)),
                   drop, Reason.PROTOCOL),
        PacketCase("Ping to the feed address", pad_to_minimum(bytes(ping_to_feed)),
                   drop, Reason.PROTOCOL),
        PacketCase("First fragment of a feed packet (has the right port)",
                   bytes(fragments[0]), drop, Reason.FRAGMENT),
        PacketCase("Later fragment of the same packet", bytes(fragments[1]),
                   drop, Reason.FRAGMENT),
        PacketCase("UDP to 234.54.12.111 (first byte wrong)",
                   bytes(feed_style_udp(destination_ip="234.54.12.111")),
                   drop, Reason.DESTINATION_IP),
        PacketCase("UDP to 233.54.12.112 (last byte wrong)",
                   bytes(feed_style_udp(destination_ip="233.54.12.112")),
                   drop, Reason.DESTINATION_IP),
        PacketCase("UDP to 111.12.54.233 (address byte-swapped)",
                   bytes(feed_style_udp(destination_ip="111.12.54.233")),
                   drop, Reason.DESTINATION_IP),
        PacketCase("Feed address as the source, another destination",
                   bytes(feed_style_udp(source_ip=FEED_IP, destination_ip="10.0.0.2")),
                   drop, Reason.DESTINATION_IP),
        PacketCase("UDP to port 26478 (wrong port)",
                   bytes(feed_style_udp(destination_port=FEED_PORT + 1)),
                   drop, Reason.DESTINATION_PORT),
        PacketCase("UDP to port 28007 (port byte-swapped)",
                   bytes(feed_style_udp(destination_port=0x6D67)),
                   drop, Reason.DESTINATION_PORT),
        PacketCase("Feed port as the source port, another destination port",
                   bytes(feed_style_udp(source_port=FEED_PORT, destination_port=SOURCE_PORT)),
                   drop, Reason.DESTINATION_PORT),
        PacketCase("Feed packet cut off at 20 bytes", good_frame[:20], drop, Reason.TOO_SHORT),
        PacketCase("Feed packet cut off at 37 bytes (half the port)", good_frame[:37],
                   drop, Reason.TOO_SHORT),
        PacketCase("Feed packet cut off at 38 bytes (just after the port)", good_frame[:38],
                   keep, Reason.MATCH),
        PacketCase("Feed packet cut off at 8 bytes (one bus word)", good_frame[:8],
                   drop, Reason.TOO_SHORT),
        PacketCase("Feed packet with two VLAN tags",
                   bytes(feed_style_udp(vlan_ids=(CAPTURE_VLAN_ID, 200))),
                   drop, Reason.ETHERTYPE, expected_has_vlan_tag=True),
        PacketCase("Feed packet with one VLAN tag, every tag-number bit set", tag_bits_all_set,
                   keep, Reason.MATCH, expected_has_vlan_tag=True),
        PacketCase("Tagged feed packet with an IP option (longer IP header)",
                   bytes(feed_style_udp(ip_options=[IPOption_Router_Alert()],
                                        vlan_ids=one_tag)),
                   drop, Reason.VERSION_LENGTH, expected_has_vlan_tag=True),
        PacketCase("Tagged first fragment of a feed packet (has the right port)",
                   bytes(tagged_fragments[0]), drop, Reason.FRAGMENT,
                   expected_has_vlan_tag=True),
        PacketCase("Tagged TCP to the feed address and port",
                   pad_to_minimum(bytes(tagged_tcp_to_feed)), drop, Reason.PROTOCOL,
                   expected_has_vlan_tag=True),
        PacketCase("Tagged UDP to 234.54.12.111 (first byte wrong)",
                   bytes(feed_style_udp(destination_ip="234.54.12.111", vlan_ids=one_tag)),
                   drop, Reason.DESTINATION_IP, expected_has_vlan_tag=True),
        PacketCase("Tagged UDP to 233.54.12.112 (last byte wrong)",
                   bytes(feed_style_udp(destination_ip="233.54.12.112", vlan_ids=one_tag)),
                   drop, Reason.DESTINATION_IP, expected_has_vlan_tag=True),
        PacketCase("Tagged UDP to port 26478 (wrong port)",
                   bytes(feed_style_udp(destination_port=FEED_PORT + 1, vlan_ids=one_tag)),
                   drop, Reason.DESTINATION_PORT, expected_has_vlan_tag=True),
        PacketCase("Tagged UDP to port 28007 (port byte-swapped)",
                   bytes(feed_style_udp(destination_port=0x6D67, vlan_ids=one_tag)),
                   drop, Reason.DESTINATION_PORT, expected_has_vlan_tag=True),
        PacketCase("Tagged feed packet cut off at 41 bytes (half the port)",
                   tagged_good_frame[:41], drop, Reason.TOO_SHORT, expected_has_vlan_tag=True),
        PacketCase("Tagged feed packet cut off at 42 bytes (just after the port)",
                   tagged_good_frame[:42], keep, Reason.MATCH, expected_has_vlan_tag=True),
    ]


def write_pcap(cases: list[PacketCase]) -> None:
    """Write every frame byte for byte, one millisecond apart"""
    writer = RawPcapWriter(str(PCAP_PATH), linktype=1)
    # write_packet does not add the pcap file header by itself, so write it once up front
    writer.write_header(None)
    for index, case in enumerate(cases):
        capture_time_us = int(FIRST_PACKET_TIME * 1_000_000) + 1000 * index
        writer.write_packet(case.frame, sec=capture_time_us // 1_000_000,
                            usec=capture_time_us % 1_000_000)
    writer.close()


def table_markdown(cases: list[PacketCase]) -> str:
    """Return the table of test packets, numbered as Wireshark numbers them"""
    lines = [
        f"Feed: {FEED_IP}, port {FEED_PORT}. Lengths leave out the 4-byte checksum at the end.",
        "",
        "| # | Packet | Bytes | VLAN tag | Expected | Reason |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for number, case in enumerate(cases, start=1):
        verdict_text = "keep" if case.expected_keep else "drop"
        tag_text = "yes" if case.expected_has_vlan_tag else "no"
        lines.append(f"| {number} | {case.description} | {len(case.frame)} | {tag_text}"
                     f" | {verdict_text} | {case.expected_reason.value} |")
    return "\n".join(lines) + "\n"


def main() -> int:
    cases = build_cases()

    disagreements = []
    for number, case in enumerate(cases, start=1):
        verdict = check_frame(case.frame, FEED_IP, FEED_PORT)
        model_answer = (verdict.keep, verdict.reason, verdict.has_vlan_tag)
        expected_answer = (case.expected_keep, case.expected_reason, case.expected_has_vlan_tag)
        if model_answer != expected_answer:
            disagreements.append(f"packet {number} ({case.description}): model says "
                                 f"{verdict.reason.name}, tagged {verdict.has_vlan_tag}; "
                                 f"expected {case.expected_reason.name}, "
                                 f"tagged {case.expected_has_vlan_tag}")

    OUTPUT_DIRECTORY.mkdir(parents=True, exist_ok=True)
    write_pcap(cases)
    TABLE_PATH.write_text(table_markdown(cases), encoding="utf-8", newline="\n")

    read_back_frames = [bytes(packet) for packet in rdpcap(str(PCAP_PATH))]
    if read_back_frames != [case.frame for case in cases]:
        disagreements.append("the pcap read back does not match the frames written")

    print(table_markdown(cases))
    print(f"Wrote {PCAP_PATH}")
    print(f"Wrote {TABLE_PATH}")
    for disagreement in disagreements:
        print(f"FAIL: {disagreement}")
    print(f"{'PASS' if not disagreements else 'FAIL'}: {len(cases)} packets, "
          f"{len(disagreements)} disagreements with the model")
    return 1 if disagreements else 0


if __name__ == "__main__":
    sys.exit(main())
