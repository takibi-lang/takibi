#!/usr/bin/env python3
"""The network peers must refuse a guest frame with a wrong checksum."""

import contextlib
import io
from pathlib import Path
import socket
import struct
import sys

from pass_line import report_pass
from peer_frame_checksums import CheckedSocket, Ledger, frame_error, tcp_kind

ROOT = Path(__file__).resolve().parent.parent


def fold(data: bytes) -> int:
    total = 0
    for i in range(0, len(data), 2):
        total += (data[i] << 8) | (data[i + 1] if i + 1 < len(data) else 0)
    while total > 0xFFFF:
        total = (total & 0xFFFF) + (total >> 16)
    return 0xFFFF - total


def frame(flags: int, data: bytes = b"", padding: bytes = b"") -> bytearray:
    ends = bytes([192, 168, 20, 2, 192, 168, 20, 1])
    tcp = struct.pack("!HHIIBBHHH", 8080, 40000, 7, 9, 0x50, flags, 65535, 0, 0) + data
    tcp = tcp[:16] + struct.pack("!H", fold(
        ends + struct.pack("!HH", 6, len(tcp)) + tcp)) + tcp[18:]
    ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(tcp), 0, 0x4000, 64, 6, 0) + ends
    ip = ip[:10] + struct.pack("!H", fold(ip)) + ip[12:]
    return bytearray(bytes(12) + b"\x08\x00" + ip + tcp + padding)


def finish(frames, status=0) -> int:
    ledger = Ledger()
    with contextlib.redirect_stdout(io.StringIO()):
        for item in frames:
            ledger.check(bytes(item))
        return ledger.finish(status)


def main() -> int:
    cases = 0
    good = {"SYN-ACK": frame(0x12), "ACK": frame(0x10, padding=bytes(6)),
            "data": frame(0x18, b"odd"), "FIN": frame(0x11), "RST": frame(0x14)}
    for kind, item in good.items():
        assert frame_error(bytes(item)) is None and tcp_kind(bytes(item)) == kind, kind
        assert finish([item]) == 0
        # The TTL, a data offset bit, a source address byte, both checksums.
        for position in (22, 46, 26, 24, 50):
            wrong = bytearray(item)
            wrong[position] ^= 1
            assert finish([item, wrong]) == 1, (kind, position)
            cases += 1
        cases += 1
    wrong = frame(0x18, b"odd")
    wrong[-1] ^= 1
    assert finish([wrong]) == 1
    assert finish([good["ACK"]], status=3) == 3, "a failed run keeps its status"
    assert finish([]) == 1, "a run that saw no TCP frame proves nothing"
    arp = bytes(12) + b"\x08\x06" + bytes(46)
    assert finish([arp, good["ACK"]]) == 0
    cases += 4

    left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    with left, right:
        ledger = Ledger()
        checked = CheckedSocket(right, ledger)
        checked.settimeout(5.0)
        left.send(bytes(good["RST"]))
        assert checked.recvfrom(2000)[0] == bytes(good["RST"])
        assert ledger.kinds == {"RST": 1}
        cases += 1

    # Both peers must take every frame through the ledger and exit by it.
    for name, uses in (("kernel_net_test.py", "CheckedSocket(socket.socket(socket.AF_INET"),
                       ("eth_tcp_echo_test.py", "LEDGER.check(reply)")):
        text = (ROOT / "scripts" / name).read_text(encoding="utf-8")
        assert uses in text and "sys.exit(LEDGER.finish(main()))" in text, name
        cases += 1
    report_pass("peer-frame-checksums controls",
                "good frames of each kind pass; a wrong IPv4 or TCP checksum fails the run",
                cases=cases)
    return 0


if __name__ == "__main__":
    sys.exit(main())
