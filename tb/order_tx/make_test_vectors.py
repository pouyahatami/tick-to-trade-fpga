# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Write random orders and addresses for order_tx_tb, with the frames that the model builds"""

import ipaddress
import random
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "tb" / "models"))

from trigger_model import OrderAddresses, OrderFrame, build_order_frame

RANDOM_SEED = 2026
ORDER_COUNT = 2000
OUTPUT_PATH = REPO_ROOT / "build" / "order_tx" / "orders.hex"


def order_line(addresses: OrderAddresses, price: int, shares: int, number: int,
               sequence: int) -> str:
    """Return one number that holds the settings, the order and both possible frames"""
    fields = [addresses.destination_mac, addresses.source_mac,
              *(ipaddress.IPv4Address(address).packed for address in
                (addresses.source_ip, addresses.exchange_ip, addresses.discard_ip)),
              addresses.source_port.to_bytes(2, "big"),
              addresses.destination_port.to_bytes(2, "big"),
              *(value.to_bytes(4, "big") for value in (price, shares, number, sequence))]
    fields += [build_order_frame(OrderFrame(committed, price, shares, number, sequence), addresses)
               for committed in (True, False)]
    return b"".join(fields).hex()


def double_carry_addresses() -> list[OrderAddresses]:
    """Return addresses whose IP checksum carries again after its first carry is added"""
    # The constant header fields add up to 0x853F: 0x4500 + 46 + 0x4011
    source_ip, first_half = 0xFFFF_FFFF, 0xFFFF
    constant_sum = 0x4500 + 46 + 0x4011 + 2 * 0xFFFF + first_half
    second_half = 0xFFFF - (constant_sum & 0xFFFF)
    address = str(ipaddress.IPv4Address(first_half << 16 | second_half))
    source = str(ipaddress.IPv4Address(source_ip))
    return [OrderAddresses(source_ip=source, exchange_ip=address, discard_ip="10.0.0.1"),
            OrderAddresses(source_ip=source, exchange_ip="10.0.0.1", discard_ip=address)]


def extreme_addresses() -> list[OrderAddresses]:
    """Return settings of all 0 and all 1 bits, which give the smallest and largest checksums"""
    zeros, ones = "0.0.0.0", "255.255.255.255"
    return [OrderAddresses(bytes(6), bytes(6), zeros, zeros, ones, 0, 0),
            OrderAddresses(b"\xff" * 6, b"\xff" * 6, ones, ones, zeros, 0xFFFF, 0xFFFF)]


def main() -> int:
    rng = random.Random(RANDOM_SEED)
    lines = [order_line(OrderAddresses(), 3_224_100, 100, 1, 12345)]
    lines += [order_line(addresses, *(rng.getrandbits(32) for _ in range(4)))
              for addresses in double_carry_addresses()]
    lines += [order_line(addresses, *[value] * 4) for addresses in extreme_addresses()
              for value in (0, 0xFFFF_FFFF)]
    while len(lines) < ORDER_COUNT:
        addresses = OrderAddresses(
            rng.randbytes(6), rng.randbytes(6),
            *(str(ipaddress.IPv4Address(rng.randbytes(4))) for _ in range(3)),
            rng.getrandbits(16), rng.getrandbits(16))
        lines.append(order_line(addresses, *(rng.getrandbits(32) for _ in range(4))))
    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_PATH.write_text("\n".join(lines) + "\n", encoding="ascii", newline="\n")
    print(f"Wrote {OUTPUT_PATH}: {len(lines)} orders")
    return 0


if __name__ == "__main__":
    sys.exit(main())
