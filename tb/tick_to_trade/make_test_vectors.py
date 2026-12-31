# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write packets for tick_to_trade_core_tb, with the model's best prices and orders"""

import argparse
import json
import random
import struct
import sys
from collections import Counter
from dataclasses import dataclass, replace
from itertools import islice
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
for module_directory in ("tb/models", "tools"):
    sys.path.insert(0, str(REPO_ROOT / module_directory))

from book_model import Book
from day_to_packets import mold_packet, ethernet_frame, read_pcap
from itch import BookOperation
from pipeline_model import FeedSettings, Pipeline
from trigger_model import StartPoint, TriggerSettings

WORD_BYTES = 8
UNTAGGED_HEADER_BYTES = 42
TAGGED_HEADER_BYTES = 46
NO_LIMIT = 0xFFFF_FFFF
START_POINT_CODES = {StartPoint.STOCK: 0, StartPoint.SHARES: 1, StartPoint.PRICE: 2}

RANDOM_SEED = 2026
FAULT_RUN_COUNT = 240
FAULTS = ("lost", "repeated", "corrupted", "cut off", "cut off, corrupted", "bad length",
          "other port", "none")

OUTPUT_DIRECTORY = REPO_ROOT / "build" / "tick_to_trade"
DAY_DIRECTORY = REPO_ROOT / "build" / "day"


@dataclass(frozen=True)
class SentFrame:
    """One frame to send. A frame that starts a run is sent after a reset"""

    data: bytes
    is_good: bool = True
    starts_run: bool = False


class RecordingBook(Book):
    """A book that notes its best prices after every operation"""

    def __init__(self, window_base: int, records: list[bytes], run: int) -> None:
        super().__init__(window_base)
        self.records = records
        self.run = run

    def apply(self, operation: BookOperation) -> None:
        super().apply(operation)
        flags = (self.best_bid is not None) << 1 | (self.best_ask is not None)
        self.records.append(struct.pack("!HBII", self.run, self.is_stale << 2 | flags,
                                        self.best_bid or 0, self.best_ask or 0))


def frame_words(frame: SentFrame) -> bytes:
    """Return 10 bytes for each word: the data, tkeep, and the flags reset, bad and last"""
    data = frame.data
    records = []
    for start in range(0, len(data), WORD_BYTES):
        word = data[start:start + WORD_BYTES]
        is_last = start + WORD_BYTES >= len(data)
        flags = ((frame.starts_run and start == 0) << 2 | (is_last and not frame.is_good) << 1
                 | is_last)
        records.append(struct.pack("!QBB", int.from_bytes(word, "little"), (1 << len(word)) - 1,
                                   flags))
    return b"".join(records)


def write_set(name: str, frames: list[SentFrame], day_settings: dict,
              start_point: StartPoint = StartPoint.SHARES, start_delay: int = 0) -> None:
    """Run the model over the frames, and write them with the model's answers"""
    settings = FeedSettings(day_settings["feed_ip"], day_settings["feed_port"],
                            day_settings["stock_number"], day_settings["window_base"],
                            TriggerSettings(start_point=start_point,
                                            maximum_frames_per_second=NO_LIMIT,
                                            maximum_total_shares=NO_LIMIT))
    directory = OUTPUT_DIRECTORY / name
    directory.mkdir(parents=True, exist_ok=True)
    operation_records: list[bytes] = []
    order_records = []
    totals: Counter[str] = Counter()
    run = -1
    with (directory / "words.bin").open("wb") as words_file:
        for frame in frames:
            if frame.starts_run:
                run += 1
                pipeline = Pipeline(settings)
                pipeline.book = RecordingBook(settings.window_base, operation_records, run)
                pipeline.trigger.armed = True
            orders = pipeline.receive_frame(frame.data, frame.is_good)
            totals["committed"] += sum(order.committed for order in orders)
            totals["discarded"] += sum(not order.committed for order in orders)
            order_records += [struct.pack("!HBII", run, order.committed, order.price,
                                          order.sequence) for order in orders]
            words_file.write(frame_words(frame))
    # One record of a run that does not exist ends each list
    end_record = struct.pack("!HBII", 0xFFFF, 0, 0, 0)
    (directory / "operations.bin").write_bytes(b"".join(operation_records) + end_record)
    (directory / "orders.bin").write_bytes(b"".join(order_records) + end_record)
    feed_ip = "".join(f"{int(part):02x}" for part in settings.feed_ip.split("."))
    (directory / "settings.txt").write_text(
        f"{feed_ip} {settings.feed_port:x} {settings.stock_number:x} {settings.window_base:x}"
        f" {START_POINT_CODES[start_point]} {start_delay}\n", encoding="ascii", newline="\n")
    print(f"Wrote {directory}: {len(frames)} frames, {len(operation_records)} operations,"
          f" {totals['committed']} orders, {totals['discarded']} discarded")


def day_frames(name: str) -> tuple[list[SentFrame], dict]:
    frames = [SentFrame(frame) for _, frame in read_pcap(DAY_DIRECTORY / f"{name}.pcap")]
    frames[0] = replace(frames[0], starts_run=True)
    return frames, json.loads((DAY_DIRECTORY / f"{name}.json").read_text(encoding="utf-8"))


def messages_of(frame: bytes) -> tuple[int, list[bytes]]:
    """Return the first sequence number and the messages of a feed frame"""
    header_bytes = TAGGED_HEADER_BYTES if frame[12:14] == b"\x81\x00" else UNTAGGED_HEADER_BYTES
    sequence, count = struct.unpack_from("!QH", frame, header_bytes + 10)
    position = header_bytes + 20
    messages = []
    for _ in range(count):
        length = int.from_bytes(frame[position:position + 2], "big")
        messages.append(frame[position + 2:position + 2 + length])
        position += 2 + length
    return sequence, messages


def damaged(frame: bytes, fault: str, rng: random.Random) -> list[SentFrame]:
    """Return what arrives in place of one good frame"""
    header_bytes = TAGGED_HEADER_BYTES if frame[12:14] == b"\x81\x00" else UNTAGGED_HEADER_BYTES
    if fault == "lost":
        return []
    if fault == "repeated":
        return [SentFrame(frame), SentFrame(frame)]
    if fault.startswith("cut off"):
        return [SentFrame(frame[:rng.randrange(header_bytes, len(frame))], fault == "cut off")]
    if fault == "none":
        return [SentFrame(frame)]
    changed = bytearray(frame)
    if fault == "corrupted":
        for _ in range(rng.randrange(1, 4)):
            changed[rng.randrange(header_bytes, len(frame))] ^= 1 << rng.randrange(8)
        return [SentFrame(bytes(changed), False)]
    if fault == "bad length":
        changed[header_bytes + 21] ^= rng.randrange(1, 64)
        return [SentFrame(bytes(changed))]
    changed[header_bytes - 5] ^= 1
    return [SentFrame(bytes(changed)), SentFrame(frame)]


def fault_frames(source: list[SentFrame]) -> list[SentFrame]:
    """Return many short runs of real messages, regrouped and with one fault in each"""
    rng = random.Random(RANDOM_SEED)
    messages = [message for frame in islice(source, 1500) for message in messages_of(frame.data)[1]]
    frames = []
    for run in range(FAULT_RUN_COUNT):
        fault = FAULTS[run % len(FAULTS)]
        run_frames = []
        position = 0
        # Big packets build the starting book quickly, then small ones follow as on a real day
        while position < 900:
            count = rng.randrange(20, 35) if position < 420 else rng.choice((1, 1, 1, 2, 3, 8))
            group = messages[position:position + count]
            run_frames.append(ethernet_frame(mold_packet(position + 1, group),
                                             rng.random() < 0.5))
            position += count
        fault_index = rng.randrange(20, len(run_frames) - 20)
        sent = [SentFrame(frame) for frame in run_frames]
        sent[fault_index:fault_index + 1] = damaged(run_frames[fault_index], fault, rng)
        sent[0] = replace(sent[0], starts_run=True)
        frames += sent
    return frames


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hour", action="store_true",
                        help="also write the set for 09:30 to 10:30, about 80 MB")
    arguments = parser.parse_args()
    minute, minute_settings = day_frames("spy_open")
    write_set("minute_shares", minute, minute_settings)
    # A start on the stock waits 2 cycles, because the price is 4 to 5 words behind the stock
    write_set("minute_stock", minute, minute_settings, StartPoint.STOCK, start_delay=2)
    write_set("minute_price", minute, minute_settings, StartPoint.PRICE)
    write_set("faults", fault_frames(minute), minute_settings)
    if arguments.hour:
        write_set("hour_shares", *day_frames("spy_0930_1030"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
