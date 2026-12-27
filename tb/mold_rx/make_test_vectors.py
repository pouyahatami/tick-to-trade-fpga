# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write the packet sets that mold_rx_tb reads, as 64-bit words with the model's answers"""

import random
import struct
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
for module_directory in ("tb/models", "tb/pkt_filter", "tools"):
    sys.path.insert(0, str(REPO_ROOT / module_directory))

from scapy.utils import rdpcap

from day_to_packets import FEED_IP, FEED_PORT, ethernet_frame
from mold_rx_model import END_OF_SESSION_COUNT, MoldRx, MoldVerdict
from pkt_filter_model import check_frame

WORD_BYTES = 8
UNTAGGED_HEADER_BYTES = 42
TAGGED_HEADER_BYTES = 46
UNTAGGED_PORT_WORD = 4
TAGGED_PORT_WORD = 5
UNTAGGED_COUNT_WORD = 7
TAGGED_COUNT_WORD = 8
MOLD_HEADER_BITS = 160

SESSION = b"SESSION001"
OTHER_SESSION = b"SESSION002"
# Every byte differs, so a byte taken from the wrong place changes the number
START = 0x0102030405060708

RANDOM_SEED = 2026
RANDOM_PACKET_COUNT = 4000

OUTPUT_DIRECTORY = REPO_ROOT / "build" / "mold_rx"
CAPTURE_PATH = REPO_ROOT / "build" / "captures" / "MessageSequence.pcap"


@dataclass(frozen=True)
class Stimulus:
    """One packet to send. filler holds what the unused bytes of a cut-off last word contain"""

    description: str
    frame: bytes
    is_good: bool = True
    reset_before: bool = False
    filler: bytes = b""


def feed_frame(sequence: int, count: int, tagged: bool, session: bytes = SESSION,
               payload: bytes | None = None) -> bytes:
    """Return a feed packet whose messages are filler bytes, because mold_rx does not read them"""
    if payload is None:
        payload = b"" if count in (0, END_OF_SESSION_COUNT) else bytes(range(1, 22)) * count
    return ethernet_frame(struct.pack("!10sQH", session, sequence, count) + payload, tagged)


def other_frame(tagged: bool) -> bytes:
    """Return a packet for another port whose sequence number would be a gap"""
    frame = bytearray(feed_frame(START + 1000, 1, tagged))
    port_byte = (TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES) - 5
    frame[port_byte] ^= 1
    return bytes(frame)


def directed_stimuli(tagged: bool) -> list[Stimulus]:
    """Return one or more packets for every row of the mold_rx table in the project spec"""
    kind = "Tagged" if tagged else "Untagged"
    stimuli = []

    def send(description, sequence, count, **options):
        frame_options = {name: options.pop(name) for name in ("session", "payload")
                         if name in options}
        stimuli.append(Stimulus(f"{kind}, {description}",
                                feed_frame(sequence, count, tagged, **frame_options), **options))

    send("first packet after reset", START, 3, reset_before=True)
    send("number as expected", START + 3, 1)
    send("number 1 too high", START + 5, 2)
    send("number as expected after the gap", START + 7, 1)
    send("whole packet already seen", START + 7, 1)
    send("much older packet", START, 3)
    send("old packet that ends 1 below the expected number", START + 5, 2)
    send("partly seen, partly new", START + 7, 2)
    send("number as expected after the errors", START + 8, 1)
    send("another session", START + 9, 1, session=OTHER_SESSION)
    send("session differs in its first byte", START + 9, 1, session=b"X" + SESSION[1:])
    send("heartbeat", START + 9, 0)
    send("heartbeat that shows 5 lost messages", START + 14, 0)
    send("number as expected after the heartbeat", START + 14, 1)
    send("heartbeat that is too low", START + 14, 0)
    send("number too high, corrupted", START + 500, 1, is_good=False)
    send("highest possible number, corrupted", 2**64 - 1, 0xFFFE, payload=b"", is_good=False)
    send("as expected, corrupted", START + 15, 1, is_good=False)
    send("as expected, sent again", START + 15, 1)
    stimuli.append(Stimulus(f"{kind}, another port", other_frame(tagged)))
    stimuli.append(Stimulus(f"{kind}, another port, corrupted", other_frame(tagged),
                            is_good=False))
    send("as expected after another port", START + 16, 1)
    send("largest count", START + 17, 0xFFFE, payload=b"")
    send("as expected after the largest count", START + 17 + 0xFFFE, 1)
    send("end of session", START + 18 + 0xFFFE, END_OF_SESSION_COUNT)
    send("end of session, sent again", START + 18 + 0xFFFE, END_OF_SESSION_COUNT)
    send("end of session that shows 2 lost messages", START + 20 + 0xFFFE, END_OF_SESSION_COUNT)
    send("end of session that is too low", START, END_OF_SESSION_COUNT)
    send("first packet after reset is corrupted", 9, 1, reset_before=True, is_good=False)
    send("first good packet has a lower number", 5, 0)
    send("as expected after a first heartbeat", 5, 2)
    send("number crosses 32 bits", 2**32 - 1, 1, reset_before=True)
    send("as expected after 32 bits", 2**32, 1)
    send("a full 32 bits too high", 2**33 + 1, 1)
    send("a full 32 bits too low", 2, 1)
    send("lowest possible number", 0, 0, reset_before=True)
    send("as expected at the lowest number", 0, 1)
    send("lowest number, sent again", 0, 1)
    send("ends at the highest number", 2**64 - 2, 1, reset_before=True)
    send("heartbeat at the highest number", 2**64 - 1, 0)
    send("just below the highest number", 2**64 - 2, 1)
    send("first packet is an end of session", START, END_OF_SESSION_COUNT, reset_before=True)
    send("messages after the end of session", START, 2)
    send("new session after the end of session", 1, 1, session=OTHER_SESSION)
    send("heartbeat too high, corrupted", START + 9, 0, is_good=False)
    send("end of session, corrupted", START + 2, END_OF_SESSION_COUNT, is_good=False)
    send("another session, corrupted", START + 2, 1, session=OTHER_SESSION, is_good=False)
    send("repeat, corrupted", START, 1, is_good=False)
    send("partly new, corrupted", START + 1, 2, is_good=False)
    send("another session with a number too high", START + 50, 1, session=OTHER_SESSION)
    send("as expected after the corrupted packets", START + 2, 1)
    send("jumbo packet", START + 3, 2, payload=bytes(range(256)) * 35)
    send("largest count that overlaps by 1", START + 4, 0xFFFE, payload=b"")
    send("as expected after the overlap", START + 5, 1)
    return stimuli


def header_flip_stimuli(tagged: bool, is_good: bool) -> list[Stimulus]:
    """Return packets with each MoldUDP64 header bit flipped, each after a fresh start"""
    kind = "Tagged" if tagged else "Untagged"
    header_bytes = TAGGED_HEADER_BYTES if tagged else UNTAGGED_HEADER_BYTES
    stimuli = []
    for bit in range(MOLD_HEADER_BITS):
        flipped = bytearray(feed_frame(START, 2, tagged))
        flipped[header_bytes + bit // 8] ^= 1 << (bit % 8)
        name = f"{kind}, header byte {bit // 8} bit {bit % 8}"
        stimuli.append(Stimulus(f"{name}, before", feed_frame(START - 1, 1, tagged),
                                reset_before=True))
        stimuli.append(Stimulus(f"{name}, flipped", bytes(flipped), is_good))
        stimuli.append(Stimulus(f"{name}, after", feed_frame(START + 2, 1, tagged)))
    return stimuli


def cut_off_stimuli(tagged: bool) -> list[Stimulus]:
    """Return a packet cut off at every length, each between two whole packets"""
    kind = "Tagged" if tagged else "Untagged"
    whole = feed_frame(START, 1, tagged)
    stimuli = [Stimulus(f"{kind}, before the cut-off packets", feed_frame(START - 1, 1, tagged),
                        reset_before=True)]
    for length in range(1, len(whole) + 1):
        for is_good in (False, True):
            stimuli.append(Stimulus(f"{kind}, cut off at {length} bytes, good={is_good:d}",
                                    whole[:length], is_good, filler=whole))
    return stimuli


def random_stimuli() -> list[Stimulus]:
    """Return the same long random run every time, mostly in order with every kind of fault"""
    rng = random.Random(RANDOM_SEED)
    stimuli = []
    next_number = START
    for number in range(RANDOM_PACKET_COUNT):
        reset_before = number == 0 or rng.random() < 0.005
        tagged = rng.random() < 0.5
        count = rng.choice((0, 1, 1, 1, 2, 3, 5, END_OF_SESSION_COUNT))
        real_count = 0 if count == END_OF_SESSION_COUNT else count
        is_good = rng.random() > 0.1
        fault = rng.choice(("none",) * 6 + ("high", "low", "session", "port", "cut off"))
        offset = {"high": rng.randrange(1, 9), "low": -rng.randrange(1, 9)}.get(fault, 0)
        session = OTHER_SESSION if fault == "session" else SESSION
        whole = feed_frame(next_number + offset, count, tagged, session)
        if fault == "port":
            whole = other_frame(tagged)
        frame = whole[:rng.randrange(1, len(whole))] if fault == "cut off" else whole
        stimuli.append(Stimulus(f"Random packet {number + 1}, {fault}", frame, is_good,
                                reset_before, filler=whole))
        if is_good and fault in ("none", "high"):
            next_number += offset + real_count
    return stimuli


def capture_stimuli() -> list[Stimulus]:
    """Return the recorded NASDAQ packets, then the same packets with the tenth one missing"""
    frames = [bytes(packet) for packet in rdpcap(str(CAPTURE_PATH))]
    whole = [Stimulus(f"Captured packet {number}", frame, reset_before=number == 1)
             for number, frame in enumerate(frames, start=1)]
    with_loss = [Stimulus(f"Captured packet {number}, packet 10 lost", frame,
                          reset_before=number == 1)
                 for number, frame in enumerate(frames, start=1) if number != 10]
    return whole + with_loss


def bus_words(frame: bytes, filler: bytes) -> list[tuple[int, int]]:
    """Split a frame into (tdata, tkeep) words, with byte 0 in the low 8 bits of tdata"""
    words = []
    for start in range(0, len(frame), WORD_BYTES):
        valid_bytes = frame[start:start + WORD_BYTES]
        unused_bytes = filler[start + len(valid_bytes):start + WORD_BYTES]
        word = (valid_bytes + unused_bytes).ljust(WORD_BYTES, b"\xff")
        words.append((int.from_bytes(word, "little"), (1 << len(valid_bytes)) - 1))
    return words


def packet_set_text(stimuli: list[Stimulus]) -> str:
    """Return the packet count, then each packet with the expected outputs, counters and words"""
    lines = [str(len(stimuli))]
    mold_rx = MoldRx()
    counters: Counter[str] = Counter()
    for stimulus in stimuli:
        if stimulus.reset_before:
            mold_rx = MoldRx()
            counters.clear()
        frame = stimulus.frame
        match = check_frame(frame, FEED_IP, FEED_PORT)
        last_word = (len(frame) - 1) // WORD_BYTES
        port_word = TAGGED_PORT_WORD if match.has_vlan_tag else UNTAGGED_PORT_WORD
        count_word = TAGGED_COUNT_WORD if match.has_vlan_tag else UNTAGGED_COUNT_WORD
        header_bytes = TAGGED_HEADER_BYTES if match.has_vlan_tag else UNTAGGED_HEADER_BYTES

        verdict = MoldVerdict(forwarded=False)
        if match.keep:
            verdict = mold_rx.check_packet(frame[header_bytes:], stimulus.is_good)
            if stimulus.is_good:
                counters["gap"] += verdict.gap
                counters["lost"] += verdict.lost_messages
                counters["repeat"] += verdict.repeat
                counters["seq_error"] += verdict.seq_error
            else:
                counters["corrupted"] += 1

        words = bus_words(frame, stimulus.filler)
        lines.append(stimulus.description)
        lines.append(f"{len(words)} {stimulus.reset_before:d} {not stimulus.is_good:d}"
                     f" {match.keep:d} {match.has_vlan_tag:d} {min(port_word, last_word)}")
        lines.append(f"{min(count_word, last_word)} {verdict.forwarded:d}"
                     f" {verdict.first_sequence:016x} {verdict.message_count}"
                     f" {verdict.gap:d} {verdict.repeat:d} {verdict.seq_error:d}"
                     f" {verdict.end_of_session:d}")
        lines.append(f"{counters['gap']} {counters['lost'] & 0xFFFF_FFFF:08x}"
                     f" {counters['repeat']} {counters['seq_error']} {counters['corrupted']}")
        lines.extend(f"{tdata:016x} {tkeep:02x}" for tdata, tkeep in words)
    return "\n".join(lines) + "\n"


def write_packet_set(file_name: str, stimuli: list[Stimulus]) -> None:
    path = OUTPUT_DIRECTORY / file_name
    path.write_text(packet_set_text(stimuli), encoding="ascii", newline="\n")
    print(f"Wrote {path}: {len(stimuli)} packets")


def main() -> int:
    OUTPUT_DIRECTORY.mkdir(parents=True, exist_ok=True)
    both = (False, True)
    write_packet_set("vectors_directed.txt",
                     [stimulus for tagged in both for stimulus in directed_stimuli(tagged)])
    write_packet_set("vectors_header_flips.txt",
                     [stimulus for tagged in both for is_good in both
                      for stimulus in header_flip_stimuli(tagged, is_good)])
    write_packet_set("vectors_cut_off.txt",
                     [stimulus for tagged in both for stimulus in cut_off_stimuli(tagged)])
    write_packet_set("vectors_random.txt", random_stimuli())

    # Remove an old set first, so the testbench never replays a capture that is gone
    (OUTPUT_DIRECTORY / "vectors_capture.txt").unlink(missing_ok=True)
    if CAPTURE_PATH.exists():
        write_packet_set("vectors_capture.txt", capture_stimuli())
    else:
        print(f"SKIP: {CAPTURE_PATH} is not present, so there is no capture set")
    return 0


if __name__ == "__main__":
    sys.exit(main())
