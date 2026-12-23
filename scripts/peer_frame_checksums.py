"""Verify the IPv4 and TCP checksums of every frame a network peer receives.

The peers used to verify them only on the boot echo exchange. A wrong checksum
in an ACK, a data segment, a FIN or an RST of the socket path would pass, as
the peers read only ports, sequence numbers and flags there. A real peer drops
such a frame.
"""

import struct

FIN, SYN, RST, ACK = 0x01, 0x02, 0x04, 0x10


def _sum(data: bytes) -> int:
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return total


def frame_error(frame: bytes):
    """What is wrong with an IPv4 frame; None for a good one or another type."""
    if len(frame) < 14 or frame[12:14] != b"\x08\x00":
        return None
    ip = frame[14:]
    if len(ip) < 20:
        return "short IPv4 header"
    header = (ip[0] & 0x0F) * 4
    total = struct.unpack("!H", ip[2:4])[0]
    # The rest of a short frame is Ethernet padding.
    if header < 20 or total < header or total > len(ip):
        return "bad IPv4 lengths"
    if _sum(ip[:header]) != 0xFFFF:
        return "bad IPv4 header checksum"
    if ip[9] != 6:
        return None
    segment = ip[header:total]
    if len(segment) < 20:
        return "short TCP header"
    pseudo = ip[12:20] + struct.pack("!BBH", 0, 6, len(segment))
    if _sum(pseudo + segment) != 0xFFFF:
        return "bad TCP checksum"
    return None


def tcp_kind(frame: bytes):
    if len(frame) < 34 or frame[12:14] != b"\x08\x00" or frame[23] != 6:
        return None
    header = 14 + (frame[14] & 0x0F) * 4
    if len(frame) < header + 20:
        return "short"
    flags = frame[header + 13]
    data = struct.unpack("!H", frame[16:18])[0] + 14 - header - (frame[header + 12] >> 4) * 4
    for bit, name in ((RST, "RST"), (SYN, "SYN-ACK"), (FIN, "FIN")):
        if flags & bit:
            return name
    return "data" if data > 0 else "ACK"


class Ledger:
    def __init__(self):
        self.kinds = {}
        self.bad = 0

    def check(self, frame: bytes) -> None:
        kind = tcp_kind(frame)
        if kind is not None:
            self.kinds[kind] = self.kinds.get(kind, 0) + 1
        error = frame_error(frame)
        if error is not None:
            self.bad += 1
            print("  %s from the guest: %s" % (error, frame[:74].hex()), flush=True)

    def finish(self, status: int) -> int:
        """The peer's exit status: a wrong checksum fails a run that passed."""
        print("  checksums of received TCP frames:   %s (%s)" % (
            "FAIL" if self.bad else "PASS",
            ", ".join("%s %d" % item for item in sorted(self.kinds.items())) or "none"),
            flush=True)
        return 1 if status == 0 and (self.bad or not self.kinds) else status


class CheckedSocket:
    """A socket whose received frames all go through the ledger."""

    def __init__(self, wrapped, ledger: Ledger):
        self._wrapped = wrapped
        self._ledger = ledger

    def __getattr__(self, name):
        return getattr(self._wrapped, name)

    def recvfrom(self, *args):
        frame, address = self._wrapped.recvfrom(*args)
        self._ledger.check(frame)
        return frame, address
