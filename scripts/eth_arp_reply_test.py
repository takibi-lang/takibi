#!/usr/bin/env python3
# Sends an ARP "who-has" request for arp_reply_stm32's configured static IP
# (192.168.10.2 -- examples/common_stm32/netconfig.tkb)
# over a raw AF_PACKET socket on a physical point-to-point link to the real
# STM32F746G-DISCOVERY board, and verifies the ARP reply: OPER=2 (reply),
# SHA/SPA are the responder's MAC/IP, THA/TPA echo back the requester's, and
# the Ethernet source MAC matches SHA. Same checks as scripts/arp_test.py
# (the QEMU/virtio-net counterpart) -- see that file for the non-hardware
# version.
#
# ARP frames are only 42 bytes (14-byte Ethernet header + 28-byte ARP
# payload), below Ethernet's 60-byte minimum -- the sending NIC pads our
# request to 60 bytes before it hits the wire, and ARP's EtherType (0x0806)
# is >= 0x600, so it's Ethernet-II framed and the STM32 MAC's automatic
# pad/CRC stripping cannot strip that padding on receive (same reasoning as
# scripts/eth_net_echo_test.py's module comment). The reply therefore comes
# back with trailing bytes beyond the real 42-byte ARP reply -- check_reply()
# below only looks at the first 42 bytes, tolerating that padding, exactly
# like eth_net_echo_test.py's prefix comparison.
#
# Needs CAP_NET_RAW (run via sudo, or `make hwcheck-net` which already does)
# and ETH_TEST_IFACE pointed at the wired interface (default enp4s0).
#
# Exit code only (0 = pass, 1 = fail).

import os
import socket
import sys
import time

IFACE = os.environ.get("ETH_TEST_IFACE", "enp4s0")
# ETH_TEST_SUBNET: the first three octets of the point-to-point link's
# /24, e.g. "192.168.10" for STM32's own enp4s0 (the default, matching
# examples/common_stm32/netconfig.tkb) or "192.168.20" for RPi3's enp5s0
# (examples/common_rpi3/netconfig.tkb) -- see either netconfig.tkb's own
# comment for why each target gets its own dedicated /24. Every address
# below is derived from this one prefix so a different target only needs
# this single override, not four separate hardcoded constants.
SUBNET = os.environ.get("ETH_TEST_SUBNET", "192.168.10")
_subnet_octets = [int(o) for o in SUBNET.split(".")]
ARP_ETHERTYPE = bytes([0x08, 0x06])

REQUESTER_MAC = bytes([0x02, 0x00, 0x00, 0x00, 0x00, 0x01])
_requester_ip = os.environ.get("ARP_TEST_REQUESTER_IP")
if _requester_ip is None:
    REQUESTER_IP = bytes(_subnet_octets + [55])
else:
    REQUESTER_IP = bytes(int(octet) for octet in _requester_ip.split("."))
TARGET_IP = bytes(_subnet_octets + [2])    # must match netconfig.tkb's OUR_IP
OTHER_IP = bytes(_subnet_octets + [200])   # some IP arp_reply does NOT own
BROADCAST_MAC = bytes([0xff] * 6)

RETRIES = 20
RETRY_TIMEOUT_SECS = 0.5
SILENCE_TIMEOUT_SECS = 1.0
RX_DRAIN_QUIET_SECS = 0.05


def read_iface_mac(iface: str) -> bytes:
    with open(f"/sys/class/net/{iface}/address") as f:
        return bytes(int(b, 16) for b in f.read().strip().split(":"))


def build_arp_request(requester_mac: bytes, target_ip: bytes) -> bytes:
    eth = BROADCAST_MAC + requester_mac + ARP_ETHERTYPE
    arp = (
        bytes([0x00, 0x01])    # HTYPE = Ethernet
        + bytes([0x08, 0x00])  # PTYPE = IPv4
        + bytes([6, 4])        # HLEN, PLEN
        + bytes([0x00, 0x01])  # OPER = request
        + requester_mac        # SHA
        + REQUESTER_IP         # SPA
        + bytes([0x00] * 6)    # THA (unknown, all zero)
        + target_ip             # TPA
    )
    return eth + arp


def check_reply(reply: bytes, requester_mac: bytes) -> bool:
    if len(reply) < 42:
        return False
    reply = reply[:42]
    dst_mac, src_mac, ethertype = reply[0:6], reply[6:12], reply[12:14]
    arp = reply[14:42]
    htype, ptype = arp[0:2], arp[2:4]
    hlen, plen = arp[4], arp[5]
    oper = arp[6:8]
    sha, spa, tha, tpa = arp[8:14], arp[14:18], arp[18:24], arp[24:28]
    return (
        dst_mac == requester_mac and
        ethertype == ARP_ETHERTYPE and
        htype == bytes([0x00, 0x01]) and
        ptype == bytes([0x08, 0x00]) and
        hlen == 6 and plen == 4 and
        oper == bytes([0x00, 0x02]) and
        spa == TARGET_IP and
        tha == requester_mac and
        tpa == REQUESTER_IP and
        src_mac == sha
    )


def test_who_has_us(sock: socket.socket, requester_mac: bytes) -> bool:
    frame = build_arp_request(requester_mac, TARGET_IP)
    for _attempt in range(RETRIES):
        sock.send(frame)
        deadline = time.monotonic() + RETRY_TIMEOUT_SECS
        # fixed-deadline: one ARP reply retry window on a raw socket, not a UART read (#1966)
        while time.monotonic() < deadline:
            try:
                reply = sock.recv(2000)
            except socket.timeout:
                break
            if reply[: len(frame)] == frame:
                continue  # AF_PACKET loops our own outgoing frame back -- skip it
            if check_reply(reply, requester_mac):
                return True
    return False


def drain_received_frames(sock: socket.socket) -> None:
    # A reply to the final retry can already be queued when the positive test
    # accepts an earlier copy.  Start a silence assertion from an empty queue
    # so it only judges traffic caused by the request under test.
    sock.settimeout(RX_DRAIN_QUIET_SECS)
    while True:
        try:
            sock.recv(2000)
        except socket.timeout:
            break
    sock.settimeout(RETRY_TIMEOUT_SECS)


def claims_to_be(reply: bytes, ip: bytes) -> bool:
    """Is this an ARP REPLY whose sender protocol address is `ip`?

    GitHub issue #387. The silence assertion used to fail on ANY frame that
    was not its own looped-back request, which is not what it means to
    assert. Measured on RPi5 2026-08-30: one run in five failed here with

        unexpected reply for a non-owned IP: ...c0a81402...

    and c0a81402 is 192.168.20.2 -- the board's OWN address, in a correct
    reply to somebody else's legitimate question, arriving while this window
    happened to be open. The segment is shared with the host's own stack and
    with whatever the previous run left connected, so a correct reply for the
    board's real IP is ordinary traffic, not evidence of the defect under
    test.

    What this assertion means is narrower and is now what it checks: nothing
    claimed to be OTHER_IP. A board that really did answer for an address it
    does not own still fails, because its reply would carry OTHER_IP as SPA.
    """
    if len(reply) < 42:
        return False
    reply = reply[:42]
    ethertype = reply[12:14]
    arp = reply[14:42]
    return (
        ethertype == ARP_ETHERTYPE and
        arp[0:2] == bytes([0x00, 0x01]) and   # HTYPE = Ethernet
        arp[2:4] == bytes([0x08, 0x00]) and   # PTYPE = IPv4
        arp[4] == 6 and arp[5] == 4 and
        arp[6:8] == bytes([0x00, 0x02]) and   # OPER = reply
        arp[14:18] == ip                      # SPA
    )


def test_who_has_other_stays_silent(sock: socket.socket, requester_mac: bytes) -> bool:
    # The board must not answer for an IP it doesn't own. There is no
    # "definitely never arrives" proof possible, so this waits a bit longer
    # than a real reply would take and checks that nothing CLAIMING THAT
    # ADDRESS showed up -- see claims_to_be for why the distinction is the
    # whole difference between an assertion and a flake.
    drain_received_frames(sock)
    frame = build_arp_request(requester_mac, OTHER_IP)
    sock.send(frame)
    deadline = time.monotonic() + SILENCE_TIMEOUT_SECS
    unrelated = 0
    # fixed-deadline: ARP silence window on a raw socket, not a UART read (#1966)
    while time.monotonic() < deadline:
        try:
            reply = sock.recv(2000)
        except socket.timeout:
            continue
        if reply[: len(frame)] == frame:
            continue  # our own outgoing frame looped back -- not a reply
        if claims_to_be(reply, OTHER_IP):
            print("  unexpected reply for a non-owned IP:", reply.hex())
            return False
        unrelated += 1
    # Reported rather than silent: a busy segment is not a failure here, but
    # it IS the thing that used to be reported as one, so a reader who sees
    # this test go green on a noisy wire can tell the two apart.
    if unrelated:
        print(f"  ignored {unrelated} unrelated frame(s) during the silence window")
    return True


def main() -> int:
    if not os.path.exists(f"/sys/class/net/{IFACE}"):
        print(f"error: interface {IFACE!r} not found -- set ETH_TEST_IFACE?", file=sys.stderr)
        return 1
    requester_mac = read_iface_mac(IFACE)

    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
    sock.bind((IFACE, 0))
    sock.settimeout(RETRY_TIMEOUT_SECS)

    target_str = ".".join(str(b) for b in TARGET_IP)
    other_str = ".".join(str(b) for b in OTHER_IP)

    if os.environ.get("ARP_TEST_OTHER_FIRST") == "1":
        ok2 = test_who_has_other_stays_silent(sock, requester_mac)
        print("  who-has %s (silent): %s" % (other_str, "PASS" if ok2 else "FAIL"))
        ok1 = test_who_has_us(sock, requester_mac)
        print("  who-has %s (ours):     %s" % (target_str, "PASS" if ok1 else "FAIL"))
    else:
        ok1 = test_who_has_us(sock, requester_mac)
        print("  who-has %s (ours):     %s" % (target_str, "PASS" if ok1 else "FAIL"))
        ok2 = test_who_has_other_stays_silent(sock, requester_mac)
        print("  who-has %s (silent): %s" % (other_str, "PASS" if ok2 else "FAIL"))

    return 0 if (ok1 and ok2) else 1


if __name__ == "__main__":
    sys.exit(main())
