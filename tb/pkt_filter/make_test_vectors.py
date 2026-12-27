# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write the packet sets that pkt_filter_tb reads, as 64-bit words with the model's answers"""

import random
import sys
from pathlib import Path

from scapy.utils import rdpcap

from make_test_packets import (CAPTURE_VLAN_ID, FEED_IP, FEED_PORT, OUTPUT_DIRECTORY, REPO_ROOT,
                               build_cases, feed_style_udp)
from pkt_filter_model import check_frame

WORD_BYTES = 8
# The word that holds the destination port. The filter must answer there, or on the last word
UNTAGGED_PORT_WORD = 4
TAGGED_PORT_WORD = 5

# Shares no byte with the first feed, so an RTL constant in place of a config input is caught
SECOND_FEED_IP = "10.200.3.77"
SECOND_FEED_PORT = 0x8E41

# Feeds whose bytes are all 0 or all 1, where an empty or missing field could match by accident
EXTREME_FEEDS = (("zero", "0.0.0.0", 0), ("ones", "255.255.255.255", 0xFFFF))

# The largest Ethernet frame with a VLAN tag, and a jumbo frame, both without the checksum
LONG_FRAME_BYTES = (1518, 9000)

UNTAGGED_HEADER_BYTES = 42
TAGGED_HEADER_BYTES = 46

RANDOM_SEED = 2026
RANDOM_PACKET_COUNT = 4000

CAPTURE_PATH = REPO_ROOT / "build" / "captures" / "MessageSequence.pcap"
CAPTURE_SET_NAME = "vectors_capture.txt"

NamedFrame = tuple[str, bytes]


def good_frame(feed_ip: str, feed_port: int, tagged: bool, extra_payload: bytes = b"") -> bytes:
    """Return a feed packet the filter keeps"""
    vlan_ids = (CAPTURE_VLAN_ID,) if tagged else ()
    return bytes(feed_style_udp(destination_ip=feed_ip, destination_port=feed_port,
                                vlan_ids=vlan_ids, extra_payload=extra_payload))


def verdict_word(frame: bytes, has_vlan_tag: bool) -> int:
    """Return the word on which the filter must give its answer"""
    port_word = TAGGED_PORT_WORD if has_vlan_tag else UNTAGGED_PORT_WORD
    last_word = (len(frame) - 1) // WORD_BYTES
    return min(port_word, last_word)


def bus_words(frame: bytes, feed_ip: str, feed_port: int) -> list[tuple[int, int]]:
    """Split a frame into (tdata, tkeep) words, with byte 0 in the low 8 bits of tdata"""
    # Fill the unused bytes of the last word with what a good packet holds there, so a filter
    # that ignores tkeep wrongly keeps a packet that was cut off
    starts_like_tagged = frame[12:13] == b"\x81"
    filler = good_frame(feed_ip, feed_port, starts_like_tagged)
    words = []
    for start in range(0, len(frame), WORD_BYTES):
        valid_bytes = frame[start:start + WORD_BYTES]
        unused_bytes = filler[start + len(valid_bytes):start + WORD_BYTES]
        word = (valid_bytes + unused_bytes).ljust(WORD_BYTES, b"\xff")
        words.append((int.from_bytes(word, "little"), (1 << len(valid_bytes)) - 1))
    return words


def packet_set_text(named_frames: list[NamedFrame], feed_ip: str, feed_port: int) -> str:
    """Return one packet set: the feed, the packet count, then each packet and its words"""
    feed_ip_hex = "".join(f"{int(part):02x}" for part in feed_ip.split("."))
    lines = [f"{feed_ip_hex} {feed_port:04x}", str(len(named_frames))]
    for name, frame in named_frames:
        verdict = check_frame(frame, feed_ip, feed_port)
        words = bus_words(frame, feed_ip, feed_port)
        lines.append(name)
        lines.append(f"{len(words)} {verdict.keep:d} {verdict.has_vlan_tag:d}"
                     f" {verdict_word(frame, verdict.has_vlan_tag)}")
        lines.extend(f"{tdata:016x} {tkeep:02x}" for tdata, tkeep in words)
    return "\n".join(lines) + "\n"


def second_feed_frames() -> list[NamedFrame]:
    """Return packets to the second feed, to the first, and to a mix of the two"""
    destinations = [
        ("second feed", SECOND_FEED_IP, SECOND_FEED_PORT),
        ("first feed", FEED_IP, FEED_PORT),
        ("second address, first port", SECOND_FEED_IP, FEED_PORT),
        ("first address, second port", FEED_IP, SECOND_FEED_PORT),
    ]
    return [(f"{'Tagged' if tagged else 'Untagged'} UDP to the {name}",
             good_frame(feed_ip, feed_port, tagged))
            for tagged in (False, True) for name, feed_ip, feed_port in destinations]


def header_sweep_frames() -> list[NamedFrame]:
    """Return feed packets with each header bit flipped in turn, then cut off at every length"""
    named_frames = []
    for tagged, header_bytes in ((False, UNTAGGED_HEADER_BYTES), (True, TAGGED_HEADER_BYTES)):
        kind = "Tagged" if tagged else "Untagged"
        frame = good_frame(FEED_IP, FEED_PORT, tagged)
        for bit in range(header_bytes * 8):
            flipped = bytearray(frame)
            flipped[bit // 8] ^= 1 << (bit % 8)
            named_frames.append((f"{kind}, byte {bit // 8} bit {bit % 8} flipped", bytes(flipped)))
        named_frames.extend((f"{kind}, cut off at {length} bytes", frame[:length])
                            for length in range(1, len(frame) + 1))
    return named_frames


def edge_frames() -> list[NamedFrame]:
    """Return long packets, other tag types and headers that sit where they do not count"""
    named_frames = []
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        good = good_frame(FEED_IP, FEED_PORT, tagged)
        other = good_frame(FEED_IP, FEED_PORT + 1, tagged)
        for frame_bytes in LONG_FRAME_BYTES:
            # Whole packets inside the payload start on a word, like a real packet
            for name, outer, inner in (("good, bad ones inside", good, other),
                                       ("wrong port, good ones inside", other, good)):
                frame = outer.ljust(96, b"\0") + inner.ljust(96, b"\0") * (frame_bytes // 96)
                named_frames.append((f"{kind}, {frame_bytes} bytes, {name}", frame[:frame_bytes]))
        named_frames.extend((f"{kind}, packet {number} of 3 of 1 byte", good[:1])
                            for number in range(1, 4))
        named_frames.append((f"{kind}, good after the packets of 1 byte", good))
        ip_header = (TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES) - 28
        # pkt_filter does not read the IP and UDP lengths
        for name, offset in (("IP", 2), ("UDP", 24)):
            changed = bytearray(good)
            changed[ip_header + offset:ip_header + offset + 2] = bytes(2)
            named_frames.append((f"{kind}, {name} length of 0", bytes(changed)))
    tagged_good = good_frame(FEED_IP, FEED_PORT, True)
    for tag_type in (0x88A8, 0x9100, 0x0081):
        named_frames.append((f"Tag of type 0x{tag_type:04X}", tagged_good[:12]
                             + tag_type.to_bytes(2, "big") + tagged_good[14:]))
    untagged_good = good_frame(FEED_IP, FEED_PORT, False)
    named_frames.append(("Length in place of the EtherType", untagged_good[:12]
                         + (len(untagged_good) - 14).to_bytes(2, "big") + untagged_good[14:]))
    named_frames.append(("Good after the other tag types", untagged_good))
    return named_frames


def extreme_feed_frames(feed_ip: str, feed_port: int) -> list[NamedFrame]:
    """Return packets to a feed of all 0 or all 1 bits, cut off at every length"""
    named_frames = []
    for tagged in (False, True):
        kind = "Tagged" if tagged else "Untagged"
        frame = good_frame(feed_ip, feed_port, tagged)
        named_frames.append((f"{kind}, wrong port",
                             good_frame(feed_ip, feed_port ^ 0x0100, tagged)))
        named_frames.append((f"{kind}, first feed", good_frame(FEED_IP, FEED_PORT, tagged)))
        named_frames.extend((f"{kind}, cut off at {length} bytes", frame[:length])
                            for length in range(1, len(frame) + 1))
    return named_frames


def tail_frames(tagged: bool) -> list[NamedFrame]:
    """Return a feed packet, then what is left of it when its first words are missed"""
    frame = good_frame(FEED_IP, FEED_PORT, tagged)
    return [(f"Feed packet without its first {start} bytes", frame[start:])
            for start in range(0, len(frame), WORD_BYTES)]


def random_frame(rng: random.Random) -> bytes:
    """Return a feed packet with a random payload that is often damaged in one random way"""
    tagged = rng.random() < 0.5
    header_bytes = TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES
    frame = bytearray(good_frame(FEED_IP, FEED_PORT, tagged, rng.randbytes(rng.randrange(80))))
    damage = rng.choice(("none", "none", "header byte", "cut off", "all random", "extra tag"))
    if damage == "header byte":
        frame[rng.randrange(12, header_bytes)] = rng.randrange(256)
    elif damage == "cut off":
        del frame[rng.randrange(1, header_bytes + 4):]
    elif damage == "all random":
        frame = bytearray(rng.randbytes(rng.randrange(1, 120)))
    elif damage == "extra tag":
        frame[12:12] = b"\x81\x00" + rng.randbytes(2)
    return bytes(frame)


def random_frames() -> list[NamedFrame]:
    """Return the same long random run every time"""
    rng = random.Random(RANDOM_SEED)
    return [(f"Random packet {number}", random_frame(rng))
            for number in range(1, RANDOM_PACKET_COUNT + 1)]


def write_packet_set(path: Path, named_frames: list[NamedFrame], feed_ip: str,
                     feed_port: int) -> None:
    """Write one packet set and report how many packets the model keeps"""
    path.write_text(packet_set_text(named_frames, feed_ip, feed_port), encoding="ascii",
                    newline="\n")
    kept = sum(check_frame(frame, feed_ip, feed_port).keep for _, frame in named_frames)
    print(f"Wrote {path}: {len(named_frames)} packets, {kept} kept")


def main() -> int:
    OUTPUT_DIRECTORY.mkdir(parents=True, exist_ok=True)
    directed_frames = [(case.description, case.frame) for case in build_cases()]
    write_packet_set(OUTPUT_DIRECTORY / "vectors_directed.txt", directed_frames,
                     FEED_IP, FEED_PORT)
    write_packet_set(OUTPUT_DIRECTORY / "vectors_second_feed.txt", second_feed_frames(),
                     SECOND_FEED_IP, SECOND_FEED_PORT)
    write_packet_set(OUTPUT_DIRECTORY / "vectors_header_sweep.txt", header_sweep_frames(),
                     FEED_IP, FEED_PORT)
    write_packet_set(OUTPUT_DIRECTORY / "vectors_random.txt", random_frames(),
                     FEED_IP, FEED_PORT)
    write_packet_set(OUTPUT_DIRECTORY / "vectors_edge.txt", edge_frames(), FEED_IP, FEED_PORT)
    for name, feed_ip, feed_port in EXTREME_FEEDS:
        write_packet_set(OUTPUT_DIRECTORY / f"vectors_{name}_feed.txt",
                         extreme_feed_frames(feed_ip, feed_port), feed_ip, feed_port)
    for name, tagged in (("untagged", False), ("tagged", True)):
        write_packet_set(OUTPUT_DIRECTORY / f"vectors_tails_{name}.txt", tail_frames(tagged),
                         FEED_IP, FEED_PORT)

    capture_set_path = OUTPUT_DIRECTORY / CAPTURE_SET_NAME
    # Remove an old set first, so the testbench never replays a capture that is gone
    capture_set_path.unlink(missing_ok=True)
    if CAPTURE_PATH.exists():
        capture_frames = [(f"Captured packet {number}", bytes(packet))
                          for number, packet in enumerate(rdpcap(str(CAPTURE_PATH)), start=1)]
        write_packet_set(capture_set_path, capture_frames, FEED_IP, FEED_PORT)
    else:
        print(f"SKIP: {CAPTURE_PATH} is not present, so there is no capture set")
    return 0


if __name__ == "__main__":
    sys.exit(main())
