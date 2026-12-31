# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write the operation sets that order_book_tb reads, with the best prices after each operation"""

import random
import sys
from dataclasses import dataclass
from itertools import islice
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
for module_directory in ("tb/models", "tools"):
    sys.path.insert(0, str(REPO_ROOT / module_directory))

from book_model import LEVEL_COUNT, OVERFLOW_ENTRIES, Book, StaleReason, possible_rows
from day_to_packets import read_messages
from itch import BookOperation, Kind, decode_operation

WINDOW_BASE = 3_000_000
CENT = 100
WINDOW_END = WINDOW_BASE + LEVEL_COUNT * CENT
MIDDLE_LEVEL = 2000
# The lowest window there is, and the highest one that ends within 32 bits
EXTREME_WINDOW_BASES = (0, (2**32 - LEVEL_COUNT * CENT) // CENT * CENT)
LARGEST_PRICE = 2**32 - 1
LARGEST_REFERENCE = 2**64 - 1
LARGEST_SHARES = 2**32 - 1

KIND_CODES = {Kind.ADD: 0, Kind.REDUCE: 1, Kind.DELETE: 2, Kind.REPLACE: 3}
# In the order of book_stale_t in itch_pkg.sv, first field first
STALE_FIELDS = (StaleReason.OUTSIDE_WINDOW, StaleReason.NEAR_WINDOW_EDGE,
                StaleReason.ORDER_TABLE_FULL, StaleReason.REUSED_REFERENCE,
                StaleReason.TOO_MANY_SHARES, StaleReason.UNKNOWN_ORDER)

RANDOM_SEED = 2026
RANDOM_OPERATION_COUNT = 60_000
DAY_OPERATION_COUNT = 150_000

OUTPUT_DIRECTORY = REPO_ROOT / "build" / "order_book"
DAY_PATH = REPO_ROOT / "build" / "day" / "spy_20191230.itch"
# The price window that day_to_packets.py works out for this day
DAY_WINDOW_BASE = 3_024_800


@dataclass(frozen=True)
class Step:
    """One operation. reset_before starts it on an empty book"""

    operation: BookOperation
    reset_before: bool = False


def price_at(level: int) -> int:
    return WINDOW_BASE + level * CENT


def add(reference: int, level: int, is_buy: bool = True, shares: int = 100,
        price: int | None = None) -> BookOperation:
    return BookOperation(Kind.ADD, reference, is_buy, shares,
                         price_at(level) if price is None else price)


def reduce(reference: int, shares: int) -> BookOperation:
    return BookOperation(Kind.REDUCE, reference, shares=shares)


def delete(reference: int) -> BookOperation:
    return BookOperation(Kind.DELETE, reference)


def replace(reference: int, new_reference: int, level: int, shares: int = 100,
            price: int | None = None) -> BookOperation:
    return BookOperation(Kind.REPLACE, reference, shares=shares, new_reference=new_reference,
                         price=price_at(level) if price is None else price)


def colliding_references(rng: random.Random, count: int) -> list[int]:
    """Return references that all belong to the same row in both banks"""
    # XORing any of these masks into a reference leaves both of its row numbers unchanged
    masks = []
    reduced: dict[int, tuple[int, int]] = {}
    for bit in range(64):
        first_row, second_row = possible_rows(1 << bit)
        value, combination = first_row << 11 | second_row, 1 << bit
        while value and value.bit_length() in reduced:
            other_value, other_combination = reduced[value.bit_length()]
            value ^= other_value
            combination ^= other_combination
        if value:
            reduced[value.bit_length()] = (value, combination)
        else:
            masks.append(combination)
    base = rng.getrandbits(64)
    references = {base}
    while len(references) < count:
        reference = base
        for mask in rng.sample(masks, 8):
            reference ^= mask
        references.add(reference)
    assert len({possible_rows(reference) for reference in references}) == 1
    return sorted(references, key=lambda _: rng.random())


def directed_scenarios(rng: random.Random) -> list[list[BookOperation]]:
    """Return short runs, each on an empty book"""
    middle = MIDDLE_LEVEL
    scenarios = [
        # Each kind of operation right after the add it depends on
        [add(1, middle), reduce(1, 40), reduce(1, 60), add(2, middle), delete(2),
         add(3, middle), replace(3, 4, middle + 1), replace(4, 5, middle - 1), delete(5)],
        # The same reference comes back after it was removed
        [add(7, middle), delete(7), add(7, middle + 3), reduce(7, 1), delete(7)],
        # A replace that keeps its reference
        [add(8, middle), replace(8, 8, middle + 2), delete(8)],
        # Two orders at one price, where the price stays until both are gone
        [add(1, middle), add(2, middle), add(3, middle - 1), delete(1), delete(2), delete(3)],
        # Orders with no level: a low buy, a high sell and prices between two cents
        [add(1, 0, price=WINDOW_BASE - CENT), add(2, 0, False, price=WINDOW_END),
         *(add(3 + offset, 0, price=price_at(middle) + offset) for offset in range(1, 100)),
         delete(1), delete(2), add(200, middle), delete(50)],
        # A replace moves an order out of the window and back
        [add(1, middle), replace(1, 2, 0, price=1), replace(2, 3, middle), delete(3)],
    ]
    for is_buy in (True, False):
        toward_next_best = -1 if is_buy else 1
        # The next best price is near, at the edges of a 64-bit word, and many words away
        for distance in (1, 2, 62, 63, 64, 65, 127, 128, 129, 1000, 1900):
            for start in (middle, middle // 64 * 64, middle // 64 * 64 + 63):
                next_best = start + toward_next_best * distance
                if not 64 <= next_best < LEVEL_COUNT - 64:
                    continue
                scenarios.append([add(1, next_best, is_buy), add(2, start, is_buy),
                                  delete(2), delete(1)])
        # A walk through every level the best price may have
        levels = range(64, LEVEL_COUNT - 64)
        walk = list(levels if is_buy else reversed(levels))
        scenarios.append([add(level, level, is_buy) for level in walk]
                         + [delete(level) for level in reversed(walk)])
        # The distance check at the window's edges
        for level in (0, 63, 64, LEVEL_COUNT - 65, LEVEL_COUNT - 64, LEVEL_COUNT - 1):
            scenarios.append([add(1, level, is_buy)])
        scenarios.append([add(1, 10 if is_buy else LEVEL_COUNT - 10, is_buy)])
        scenarios.append([add(1, middle, is_buy),
                          add(2, 63 if is_buy else LEVEL_COUNT - 64, is_buy),
                          delete(2), add(3, 5 if is_buy else LEVEL_COUNT - 5, is_buy), delete(1)])
        outside = WINDOW_END if is_buy else WINDOW_BASE - 1
        scenarios.append([add(1, middle, is_buy), add(2, 0, is_buy, price=outside)])
        scenarios.append([add(1, middle, is_buy), replace(1, 2, 0, price=outside)])
    scenarios += [
        [add(1, middle), delete(2)],
        [add(1, middle), reduce(2, 1)],
        [add(1, middle), replace(2, 3, middle + 5), delete(1)],
        [add(1, middle), reduce(1, 101)],
        [add(1, middle), add(1, middle + 1)],
        [add(1, middle), add(2, middle), replace(1, 2, middle)],
        [delete(1)],
        # References that differ in one bit
        *([add(1 << bit, middle + bit) for bit in bits] + [delete(1 << bit) for bit in bits]
          for bits in (range(32), range(32, 64))),
    ]
    # Fill two rows and all but one overflow entry, empty them in another order, then fill them all
    references = colliding_references(rng, 4 + OVERFLOW_ENTRIES)
    fill = [add(reference, middle + index) for index, reference in enumerate(references[:-1])]
    scenarios.append(fill + [delete(reference) for reference in
                             sorted(references[:-1], key=lambda _: rng.random())] + fill
                     + [delete(references[7]), add(references[7], middle), add(references[-1], 70)])
    return scenarios


def edge_scenarios(window_base: int) -> list[list[BookOperation]]:
    """Return the smallest and largest value of every field, for a window at any place"""
    middle = window_base + MIDDLE_LEVEL * CENT
    window_end = window_base + LEVEL_COUNT * CENT
    scenarios = [
        # References of all 0 bits and all 1 bits, which an empty table slot must not match
        [delete(0)],
        [add(0, 0, price=middle), add(LARGEST_REFERENCE, 0, False, price=middle + CENT),
         reduce(0, 1), delete(LARGEST_REFERENCE), delete(0)],
        [add(LARGEST_REFERENCE, 0, price=middle), replace(LARGEST_REFERENCE, 0, 0, price=middle),
         replace(0, LARGEST_REFERENCE, 0, price=middle + CENT), delete(LARGEST_REFERENCE)],
        # The most shares a level can hold, taken away in every way
        [add(1, 0, shares=LARGEST_SHARES, price=middle), reduce(1, LARGEST_SHARES)],
        [add(1, 0, shares=LARGEST_SHARES - 1, price=middle), add(2, 0, shares=1, price=middle),
         delete(1), reduce(2, 1)],
        [add(1, 0, shares=1, price=middle), reduce(1, LARGEST_SHARES)],
        # Taking 0 shares changes nothing
        [add(1, 0, shares=5, price=middle), reduce(1, 0), reduce(1, 5)],
        [add(1, 0, price=middle), reduce(2, 0)],
        # The two sides at one price, and a bid above the ask, do not affect each other
        [add(1, 0, True, price=middle), add(2, 0, False, price=middle), delete(1), delete(2)],
        [add(1, 0, True, price=middle + CENT), add(2, 0, False, price=middle - CENT),
         delete(2), delete(1)],
        # A replace with an unknown order must not add its new order
        [replace(1, 2, 0, price=middle), add(3, 0, price=middle), delete(2)],
        # An order that loses its last shares cannot be used again
        [add(1, 0, price=middle), reduce(1, 100), reduce(1, 1)],
        [add(1, 0, price=middle), delete(1), replace(1, 2, 0, price=middle)],
        # A replace to the same price, while another order keeps the level in use
        [add(1, 0, price=middle), add(2, 0, price=middle), replace(1, 3, 0, price=middle),
         delete(2), replace(3, 4, 0, price=middle), delete(4)],
    ]
    for is_buy in (True, False):
        for price in {0, 1, max(window_base - 1, 0), window_base, window_base + 1,
                      window_base + 64 * CENT, window_end - 65 * CENT, window_end - CENT,
                      window_end - 1, min(window_end, LARGEST_PRICE), LARGEST_PRICE}:
            scenarios.append([add(1, 0, is_buy, price=middle), add(2, 0, is_buy, price=price),
                              delete(1)])
            scenarios.append([add(1, 0, is_buy, price=middle), replace(1, 2, 0, price=price)])
    return scenarios


def steps_with_resets(scenarios: list[list[BookOperation]],
                      window_base: int = WINDOW_BASE) -> list[Step]:
    """Join the runs, with a reset only where the last run left something behind"""
    steps = []
    needs_reset = False
    for scenario in scenarios:
        book = Book(window_base)
        for index, operation in enumerate(scenario):
            steps.append(Step(operation, reset_before=needs_reset and index == 0))
            book.apply(operation)
        needs_reset = book.is_stale or bool(book.orders)
    return steps


def random_steps() -> list[Step]:
    """Return a long random run where many operations touch the orders just before them"""
    rng = random.Random(RANDOM_SEED)
    crowded = [reference for _ in range(4) for reference in colliding_references(rng, 7)]
    # A dictionary keeps insertion order, so the newest orders are at the end
    live: dict[int, int] = {}
    steps = []

    def new_reference() -> int:
        if rng.random() < 0.4:
            reference = rng.choice(crowded)
            if reference not in live:
                return reference
        return rng.getrandbits(64)

    def new_price() -> tuple[bool, int]:
        is_buy = rng.random() < 0.5
        choice = rng.random()
        if choice < 0.03:
            return is_buy, WINDOW_BASE - CENT if is_buy else WINDOW_END + CENT
        spread = 700 if choice < 0.1 else 12
        price = price_at(MIDDLE_LEVEL + rng.randrange(-spread, spread))
        return is_buy, price + (rng.randrange(1, 100) if choice > 0.97 else 0)

    while len(steps) < RANDOM_OPERATION_COUNT:
        target_orders = 5 if len(steps) // 5000 % 2 else 300
        if not live or rng.random() < (0.6 if len(live) < target_orders else 0.3):
            reference, (is_buy, price) = new_reference(), new_price()
            live[reference] = shares = rng.randrange(1, 1000)
            steps.append(Step(BookOperation(Kind.ADD, reference, is_buy, shares, price)))
            continue
        recent = rng.random() < 0.5
        reference = next(reversed(live)) if recent else rng.choice(list(live))
        choice = rng.random()
        if choice < 0.4:
            shares = live[reference] if rng.random() < 0.3 else rng.randint(1, live[reference])
            live[reference] -= shares
            if not live[reference]:
                del live[reference]
            steps.append(Step(reduce(reference, shares)))
        elif choice < 0.7:
            del live[reference]
            steps.append(Step(delete(reference)))
        else:
            del live[reference]
            new = new_reference()
            live[new] = shares = rng.randrange(1, 1000)
            # A replace keeps the side, so it stays inside the window
            steps.append(Step(replace(reference, new,
                                      MIDDLE_LEVEL + rng.randrange(-12, 12), shares)))
    return steps


def day_steps() -> list[Step]:
    operations = (decode_operation(message) for message in read_messages(DAY_PATH))
    return [Step(operation) for operation in
            islice((operation for operation in operations if operation), DAY_OPERATION_COUNT)]


def packed_hex(fields: list[tuple[int, int]]) -> str:
    """Join (value, bit width) pairs into one number, as a SystemVerilog packed struct does"""
    total = 0
    for value, bit_width in fields:
        if value >> bit_width:
            raise ValueError(f"{value} does not fit in {bit_width} bits")
        total = (total << bit_width) | int(value)
    return f"{total:x}"


def write_operation_set(file_name: str, steps: list[Step], window_base: int = WINDOW_BASE) -> None:
    """Write the operations as numbers, with the model's answers after each one"""
    lines = []
    book = Book(window_base)
    peak_overflow = 0
    stale_runs = 0
    for step in steps:
        if step.reset_before:
            stale_runs += book.is_stale
            book = Book(window_base)
        operation = step.operation
        book.apply(operation)
        peak_overflow = max(peak_overflow, book.peak_overflow_fill)
        lines.append(packed_hex([
            (step.reset_before, 1), (KIND_CODES[operation.kind], 2), (operation.reference, 64),
            (operation.new_reference, 64), (operation.is_buy, 1), (operation.shares, 32),
            (operation.price, 32), (book.best_bid is not None, 1), (book.best_bid or 0, 32),
            (book.best_ask is not None, 1), (book.best_ask or 0, 32),
            *((reason in book.stale_reasons, 1) for reason in STALE_FIELDS)]))
    path = OUTPUT_DIRECTORY / file_name
    path.write_text("\n".join(lines) + "\n", encoding="ascii", newline="\n")
    path.with_suffix(".txt").write_text(f"{window_base} {len(steps)}\n", encoding="ascii",
                                        newline="\n")
    print(f"Wrote {path}: {len(steps)} operations, peak overflow {peak_overflow},"
          f" {stale_runs + book.is_stale} stale runs")


def main() -> int:
    OUTPUT_DIRECTORY.mkdir(parents=True, exist_ok=True)
    scenarios = directed_scenarios(random.Random(RANDOM_SEED))
    write_operation_set("operations_directed.hex", steps_with_resets(scenarios))
    write_operation_set("operations_random.hex", random_steps())
    for name, window_base in zip(("lowest", "highest"), EXTREME_WINDOW_BASES):
        write_operation_set(f"operations_{name}_window.hex",
                            steps_with_resets(edge_scenarios(window_base), window_base),
                            window_base)

    # Remove an old set first, so the testbench never replays a day that is gone
    (OUTPUT_DIRECTORY / "operations_day.txt").unlink(missing_ok=True)
    if DAY_PATH.exists():
        write_operation_set("operations_day.hex", day_steps(), DAY_WINDOW_BASE)
    else:
        print(f"SKIP: {DAY_PATH} is not present, so there is no day set")
    return 0


if __name__ == "__main__":
    sys.exit(main())
