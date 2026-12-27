# SPDX-FileCopyrightText: 2026 Pouya Hatami

"""Reference model of mold_rx that checks MoldUDP64 sequence numbers"""

from dataclasses import dataclass

from itch import MOLD_HEADER_BYTES

HEARTBEAT_COUNT = 0
END_OF_SESSION_COUNT = 0xFFFF


@dataclass(frozen=True)
class MoldVerdict:
    """What mold_rx reports for one packet"""

    forwarded: bool
    first_sequence: int = 0
    # Zero for a heartbeat or an end of session
    message_count: int = 0
    gap: bool = False
    lost_messages: int = 0
    repeat: bool = False
    seq_error: bool = False
    end_of_session: bool = False


class MoldRx:
    """Sequence state that lasts from one packet to the next"""

    def __init__(self) -> None:
        self.session: bytes | None = None
        self.expected_sequence = 0

    def check_packet(self, mold_packet: bytes, is_good: bool) -> MoldVerdict:
        """Check one feed packet. is_good is False when the Ethernet checksum was wrong"""
        if len(mold_packet) < MOLD_HEADER_BYTES:
            return MoldVerdict(forwarded=False, seq_error=True)

        session = mold_packet[0:10]
        sequence = int.from_bytes(mold_packet[10:18], "big")
        count_field = int.from_bytes(mold_packet[18:20], "big")
        end_of_session = count_field == END_OF_SESSION_COUNT
        message_count = 0 if end_of_session else count_field
        next_sequence = sequence + message_count

        gap = repeat = seq_error = False
        if self.session is not None:
            if session != self.session:
                seq_error = True
            elif sequence > self.expected_sequence:
                gap = True
            elif sequence < self.expected_sequence:
                seq_error = next_sequence > self.expected_sequence
                repeat = not seq_error

        lost_messages = sequence - self.expected_sequence if gap else 0
        forwarded = not (repeat or seq_error)
        # A corrupted packet can carry a wrong number, so only a good one moves the state
        if is_good and forwarded:
            self.session = session
            self.expected_sequence = next_sequence
        return MoldVerdict(forwarded, sequence, message_count, gap, lost_messages, repeat,
                           seq_error, end_of_session)
