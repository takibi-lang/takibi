#!/usr/bin/env python3
# Host-side peer for kernel/'s QEMU virtio-net milestone (GitHub issue
# #237 M4). Unlike examples/'s own arp_test.py/icmp_echo_test.py/
# tcp_echo_test.py (each a fresh QEMU boot per protocol, since those are
# separate standalone examples), kernel/platform/qemu/init.tkb's fn main()
# runs ARP then ICMP then TCP sequentially in ONE boot --
# kernel_arp_reply_once() replies to exactly one valid request and
# returns, then kernel_icmp_reply_once() starts waiting, then
# kernel_tcp_echo_check() -- so this script drives all three in that
# order against the same running QEMU instance, over the same UDP-backed
# -netdev dgram transport (one UDP datagram == one raw Ethernet frame)
# those scripts already use.
#
# The TCP half is adapted from scripts/tcp_echo_test.py (the proven
# QEMU/virtio-net counterpart for examples/tcp_echo) -- same frame
# builder, same checksum helpers, same handshake/echo/close/reconnect
# ordering, retargeted at kernel/net/netconfig.tkb's own MAC/IP.
# kernel/kernel/tcp_evidence.tkb's kernel_tcp_echo_check() returns Verified only once
# it has counted >= 2 completed handshakes, >= 1 echo, and >= 1 close, so
# the reconnect at the end is load-bearing, not decorative. The
# "SYN with TCP options" case that script also covers is deliberately not
# ported: it leaves a half-open connection that its own version clears
# with an RST, and kernel_tcp_echo_check() drives a single connection
# slot, so a stuck half-open would block the real handshake below.
#
# Exit code only (0 = pass, 1 = fail).

import os
import socket
import struct
import sys
import time
from pathlib import Path

from peer_frame_checksums import CheckedSocket, Ledger

LEDGER = Ledger()

QEMU_HOST = "127.0.0.1"
MODE_FLAGS = {"--fast"}
RAW_ARGS = sys.argv[1:]
FAST_MODE = "--fast" in RAW_ARGS
FILE_FLAGS = ("--interactive-ready-file", "--daemon-ready-file",
              "--init-ready-file", "--network-ready-file",
              "--httpd-peer-guard-file", "--postmortem-request-file",
              "--uart-progress-file")


def path_argument(flag):
    if flag not in RAW_ARGS:
        return None
    index = RAW_ARGS.index(flag)
    if index + 1 >= len(RAW_ARGS):
        raise SystemExit(f"{flag} requires a path")
    return Path(RAW_ARGS[index + 1])


INTERACTIVE_READY_FILE = path_argument("--interactive-ready-file")
# The UART driver touches this when the guest announces the HTTP listener the
# first request phase below talks to. Without it that phase raced the boot: it
# printed "waiting for HTTP daemon listener", drained stale frames until 0.25s
# of quiet, and then made exactly one attempt per client port. On a fast
# machine the guest was already serving; on a slower one it was not, and the
# peer failed with no line saying why.
DAEMON_READY_FILE = path_argument("--daemon-ready-file")
INIT_READY_FILE = path_argument("--init-ready-file")
NETWORK_READY_FILE = path_argument("--network-ready-file")
HTTPD_GUARD_FILE = path_argument("--httpd-peer-guard-file")
UART_PROGRESS_FILE = path_argument("--uart-progress-file")
# GitHub issue #593: a step that fails while the guest is still running
# leaves no evidence of where the guest was -- the lane takes a DDB walk only
# when the guest goes silent. Touching this asks the UART driver to BREAK in
# and walk now, while the processes the step talked to are still where they
# stopped.
POSTMORTEM_REQUEST_FILE = path_argument("--postmortem-request-file")


def request_postmortem(reason: str) -> None:
    if POSTMORTEM_REQUEST_FILE is None:
        return
    POSTMORTEM_REQUEST_FILE.write_text(reason + "\n", encoding="ascii")
    # Give the driver time to stop the guest before later steps talk to it,
    # so the walk shows this failure's state rather than theirs.
    time.sleep(5.0)
HTTPD_IDLE_SECONDS = float(os.environ.get("KERNEL_HTTPD_IDLE_SECONDS", "0"))
if HTTPD_IDLE_SECONDS < 0:
    raise SystemExit("KERNEL_HTTPD_IDLE_SECONDS must be nonnegative")


def guard_httpd_peer(seconds: float) -> None:
    """Publish when the current planned silence or request must finish."""
    if HTTPD_GUARD_FILE is None:
        return
    staged = HTTPD_GUARD_FILE.with_name(HTTPD_GUARD_FILE.name + ".tmp")
    staged.write_text(str(time.monotonic() + seconds), encoding="ascii")
    staged.replace(HTTPD_GUARD_FILE)


# Every readiness wait below has to expire while this process is still alive
# to say so. Each lane runs this script as `timeout "$CEILING_SECS" python3
# ...`, and a wait that outlasts that is killed with status 124 and prints
# nothing -- the diagnostic that names which marker never arrived is exactly
# what a person needs, and exactly what would be lost.
#
# GitHub issue #620: each wait gets its own budget, counted from when it
# starts and is renewed when the shared UART capture gains bytes. The outer
# ceiling still bounds a guest that emits forever without the required marker.
# The single budget failed guests that were merely slow: under allcheck's load a boot took 49 s where
# it takes 31 s alone, and the 31 s HTTPd idle then ran the peer past 90 s
# with the kernel answering every request. A wait still gives up short of the
# ceiling by MARKER_SAFETY_SECONDS, whatever its own budget says.
#
# GitHub issue #1554: the fixed 270 s ceiling killed peers whose guest was
# still answering under allcheck load (a 2x slowdown put the listener at
# 253 s). A ceiling of 0, now the default, means none: every wait is bounded
# by guest progress, and the UART driver's --max-bytes cap bounds a runaway
# guest by output volume.
#
# The defaults must stay equal to the shells' own `${KERNEL_QEMU_TIMEOUT:-90}`
# and `${KERNEL_QEMU_CEILING:-0}`: when a variable is unset the shell uses
# its default and this uses this one, and a disagreement would put the
# deadline back on the wrong side of the kill. `make cicheck-as-ci` sets 240
# and 0, so both sides move together there.
STARTED_AT = time.monotonic()
PHASE_BUDGET_SECONDS = float(os.environ.get("KERNEL_QEMU_TIMEOUT", "90"))
OUTER_BUDGET_SECONDS = float(os.environ.get("KERNEL_QEMU_CEILING", "0"))
MARKER_SAFETY_SECONDS = 10.0
MARKER_BUDGET_SECONDS = max(5.0, PHASE_BUDGET_SECONDS - MARKER_SAFETY_SECONDS)


def phase_note(name: str, state: str) -> None:
    """Report the peer clock; this neither renews nor moves any deadline.

    The shell's timeout starts before Python imports, so remaining is relative
    to STARTED_AT, not a claim to know the exact external kill instant.
    """
    now = time.monotonic()
    print("  peer phase: name=%s state=%s monotonic=%.6f elapsed=%.3f "
          "remaining=%.3f origin=peer-start" %
          (name, state, now, now - STARTED_AT,
           (STARTED_AT + OUTER_BUDGET_SECONDS - now
            if OUTER_BUDGET_SECONDS > 0 else float("inf"))), flush=True)


def uart_progress_stamp():
    """Only captured bytes count as guest progress, not a touched log."""
    if UART_PROGRESS_FILE is None:
        return None
    try:
        stat = UART_PROGRESS_FILE.stat()
    except FileNotFoundError:
        return None  # The UART driver may not have opened its capture yet.
    except OSError as error:
        raise RuntimeError(f"cannot observe UART progress at "
                           f"{UART_PROGRESS_FILE}: {error}") from error
    return (stat.st_dev, stat.st_ino, stat.st_size) if stat.st_size else None


def wait_for_marker(marker, label):
    """Renew a readiness wait on UART progress, bounded by the outer ceiling."""
    phase_note(label, "wait-begin")
    began = time.monotonic()
    last_progress = began
    stamp = uart_progress_stamp()
    guarded_deadline = None
    ceiling = (STARTED_AT + OUTER_BUDGET_SECONDS - MARKER_SAFETY_SECONDS
               if OUTER_BUDGET_SECONDS > 0 else float("inf"))
    while not marker.exists():
        now = time.monotonic()
        updated = uart_progress_stamp()
        if updated is not None and updated != stamp:
            last_progress = now
        stamp = updated
        deadline = min(last_progress + MARKER_BUDGET_SECONDS, ceiling)
        if now >= deadline:
            reason = ("outer ceiling reached" if now >= ceiling else
                      "no UART progress for %.1fs" % (now - last_progress))
            print("  waited %.1fs for the %s marker and it never arrived "
                  "(%s; no-progress budget %.1fs)" %
                  (now - began, label, reason, MARKER_BUDGET_SECONDS))
            phase_note(label, "wait-failed")
            return False
        if deadline != guarded_deadline:
            # Share this finite wait with the UART watchdog. Renew only on
            # captured guest bytes; a silent peer cannot keep DDB suppressed.
            guard_httpd_peer(deadline - now)
            guarded_deadline = deadline
        time.sleep(0.1)
    phase_note(label, "ready")
    return True


POSITIONAL_ARGS = [
    arg for index, arg in enumerate(RAW_ARGS)
    if arg not in MODE_FLAGS and arg not in FILE_FLAGS and
    not (index > 0 and RAW_ARGS[index - 1] in FILE_FLAGS)
]
QEMU_PORT = int(POSITIONAL_ARGS[0]) if len(POSITIONAL_ARGS) > 0 else 17771
LOCAL_PORT = int(POSITIONAL_ARGS[1]) if len(POSITIONAL_ARGS) > 1 else 17772

CLIENT_MAC = bytes([0x02, 0x00, 0x00, 0x00, 0x00, 0x01])
CLIENT_IP = bytes([192, 168, 20, 55])
SERVER_MAC = bytes([0x02, 0x00, 0x20, 0x00, 0x00, 0x02])  # kernel/net/netconfig.tkb's OUR_MAC
SERVER_IP = bytes([192, 168, 20, 2])                      # kernel/net/netconfig.tkb's OUR_IP
SERVER_PORT = 7                                           # kernel/net/tcp.tkb's TCP_ECHO_PORT
HTTP_SERVER_PORT = 8080
# GitHub issue #1227: the server's initial sequence number is per
# connection (RFC 6528, kernel/net/tcp_isn.tkb), so each handshake learns it
# from the SYN-ACK, keyed by the client port, and the later checks of that
# connection use it. Two handshakes must not share one.
SERVER_ISNS = {}


def server_isn(client_port: int) -> int:
    return SERVER_ISNS[client_port]


def seq_add(seq: int, n: int) -> int:
    return (seq + n) & 0xFFFFFFFF

BROADCAST_MAC = bytes([0xff] * 6)
ARP_ETHERTYPE = bytes([0x08, 0x06])
IPV4_ETHERTYPE = bytes([0x08, 0x00])

RETRIES = 30
RETRY_TIMEOUT_SECS = 0.5
RESET_RETRY_SECS = 0.5
# GitHub issue #876: past the guest's first repeated SYN-ACK, at 1 s.
INIT_LATE_ACK_SECS = 1.5
SILENCE_TIMEOUT_SECS = 1.0

FLAG_FIN = 0x01
FLAG_SYN = 0x02
FLAG_RST = 0x04
FLAG_PSH = 0x08
FLAG_ACK = 0x10

HANDSHAKE_CLIENT_PORT = 43210
HANDSHAKE_CLIENT_ISN = 500
DATA_ECHO_PAYLOAD = b"Hello, TCP echo!"
RECONNECT_CLIENT_PORT = 43211
RECONNECT_CLIENT_ISN = 900
HTTP_CLIENT_PORTS = (43300, 43301, 43302, 43303)
HTTP_CLIENT_ISNS = (1200, 2200, 3200, 4200)
# A phase must not reuse a previous phase's TCP tuple: delayed responses
# and retransmissions would then pass the port filter for a new handshake.
# Explicit echo reconnect coverage above remains separate from these HTTP
# body/content-type and concurrent-worker checks.
HTTP_CONCURRENT_CLIENT_PORTS = (43304, 43305)
HTTP_CONCURRENT_CLIENT_ISNS = (5200, 6200)
HTTP_FIXTURE_CLIENT_PORTS = (43306, 43307)
HTTP_FIXTURE_CLIENT_ISNS = (7200, 8200)
WINDOW_CLIENT_PORT = 43308
WINDOW_CLIENT_ISN = 9200
WINDOW_BYTES = 64
REPO_ROOT = Path(__file__).resolve().parents[1]
HTTP_ASSETS = (
    ("/", REPO_ROOT / "kernel/tests/ext2/index.html", "text/html"),
    ("/index.html", REPO_ROOT / "kernel/tests/ext2/index.html", "text/html"),
    ("/about.html", REPO_ROOT / "kernel/tests/ext2/about.html", "text/html"),
    ("/icon.png", REPO_ROOT / "kernel/tests/ext2/icon.png", "image/png"),
)
INIT_SERVER_PORT = 8080
INIT_CLIENT_PORTS = (43210, 43211)
# GitHub issues #1953/#1954: C1, C2 (overflow) and C3.
INIT_QUEUE_CLIENT_PORTS = (43213, 43214, 43215)
INIT_CLIENT_ISNS = (500, 900)
INIT_SOCKET_B_INPUT = b"second-B"
INIT_SOCKET_B_RESPONSE = b"conn-B\n!"
INIT_SOCKET_A_RESPONSE = b"HTTP/1.0 200 OK\r\n\r\n"
INIT_LARGE_RESPONSE = b"Z" * 1461
# GitHub issue #761: after conn-B, connection B receives a long segment, the
# fixture answers it with one byte, then B receives a short one; the fixture
# checks the short read carries none of the long segment's tail.
INIT_RX_STALE_LONG = bytes(0x40 + i % 31 for i in range(1000))
INIT_RX_STALE_SHORT = b"s" * 10
INIT_RX_STALE_READY = b"k"
# GitHub issue #842: the byte the peer sends on connection A only once it
# has the whole response, whose first segment the kernel dropped once.
INIT_BLOCKED_READ_REPLY = b"r"
# GitHub issue #846: the byte the fixture sends on A (dropped once) before
# it blocks reading B, and the byte B gets only once A's has arrived.
INIT_UNREAD_A = b"p"
INIT_UNREAD_B_REPLY = b"q"
# GitHub issue #1121: the fixture's byte on B that the peer answers with a
# FIN, and its byte on A that the peer answers with an RST (#1793: a bare
# one, sent with the FIN once both bytes are in).
INIT_FIN_TRIGGER_B = b"y"
INIT_RESET_TRIGGER_A = b"z"


def checksum_add(data: bytes, sum_in: int = 0) -> int:
    if len(data) % 2:
        data += b"\x00"
    s = sum_in
    for i in range(0, len(data), 2):
        s += (data[i] << 8) | data[i + 1]
    return s


def checksum_fold(s: int) -> int:
    while s >> 16:
        s = (s & 0xffff) + (s >> 16)
    return (~s) & 0xffff


def inet_checksum(data: bytes) -> int:
    return checksum_fold(checksum_add(data))


# -- ARP ---------------------------------------------------------------

def build_arp_request(target_ip: bytes) -> bytes:
    eth = BROADCAST_MAC + CLIENT_MAC + ARP_ETHERTYPE
    arp = (
        bytes([0x00, 0x01])
        + bytes([0x08, 0x00])
        + bytes([6, 4])
        + bytes([0x00, 0x01])
        + CLIENT_MAC
        + CLIENT_IP
        + bytes([0x00] * 6)
        + target_ip
    )
    return eth + arp


def check_arp_reply(reply: bytes) -> bool:
    if len(reply) < 42:
        return False
    dst_mac, src_mac, ethertype = reply[0:6], reply[6:12], reply[12:14]
    arp = reply[14:42]
    oper = arp[6:8]
    sha, spa, tha, tpa = arp[8:14], arp[14:18], arp[18:24], arp[24:28]
    return (
        dst_mac == CLIENT_MAC and
        ethertype == ARP_ETHERTYPE and
        oper == bytes([0x00, 0x02]) and
        spa == SERVER_IP and
        tha == CLIENT_MAC and
        tpa == CLIENT_IP and
        src_mac == sha
    )


# -- ICMP --------------------------------------------------------------

def build_icmp_echo(payload: bytes, ident: int, seq: int) -> bytes:
    icmp = struct.pack("!BBHHH", 8, 0, 0, ident, seq) + payload
    csum = inet_checksum(icmp)
    icmp = struct.pack("!BBHHH", 8, 0, csum, ident, seq) + payload

    total_len = 20 + len(icmp)
    ip_hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, 0, 0, 64, 1, 0,
                          CLIENT_IP, SERVER_IP)
    ip_csum = inet_checksum(ip_hdr)
    ip_hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, 0, 0, 64, 1, ip_csum,
                          CLIENT_IP, SERVER_IP)

    eth = SERVER_MAC + CLIENT_MAC + IPV4_ETHERTYPE
    return eth + ip_hdr + icmp


def check_icmp_reply(reply: bytes, payload: bytes, ident: int, seq: int) -> bool:
    if len(reply) < 34 + 8:
        return False
    eth_dst, eth_src, ethertype = reply[0:6], reply[6:12], reply[12:14]
    ip = reply[14:34]
    icmp = reply[34:]
    return (
        eth_dst == CLIENT_MAC and eth_src == SERVER_MAC and
        ethertype == IPV4_ETHERTYPE and
        ip[12:16] == SERVER_IP and ip[16:20] == CLIENT_IP and
        inet_checksum(ip) == 0 and
        icmp[0] == 0 and icmp[1] == 0 and
        inet_checksum(icmp) == 0 and
        icmp[4:6] == struct.pack("!H", ident) and
        icmp[6:8] == struct.pack("!H", seq) and
        icmp[8:] == payload
    )


# -- TCP ---------------------------------------------------------------

def build_tcp_frame(client_port: int, seq: int, ack: int, flags: int,
                    data: bytes = b"", server_port: int = SERVER_PORT,
                    corrupt_tcp_checksum: bool = False, client_ip: bytes = CLIENT_IP,
                    window: int = 65535) -> bytes:
    tcp_no_csum = struct.pack("!HHIIBBHHH", client_port, server_port, seq, ack,
                              (5 << 4), flags, window, 0, 0) + data
    pseudo = client_ip + SERVER_IP + bytes([0, 6]) + struct.pack("!H", len(tcp_no_csum))
    csum = checksum_fold(checksum_add(pseudo + tcp_no_csum))
    if corrupt_tcp_checksum:
        csum ^= 0xffff
    tcp = struct.pack("!HHIIBBHHH", client_port, server_port, seq, ack,
                      (5 << 4), flags, window, csum, 0) + data

    total_len = 20 + len(tcp)
    ip_no_csum = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, 0, 0, 64, 6, 0,
                             client_ip, SERVER_IP)
    ip_csum = checksum_fold(checksum_add(ip_no_csum))
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, 0, 0, 64, 6, ip_csum,
                     client_ip, SERVER_IP)

    eth = SERVER_MAC + CLIENT_MAC + IPV4_ETHERTYPE
    return eth + ip + tcp


def send_and_wait(sock: socket.socket, frame: bytes, replay_frame: bytes | None = None):
    """The first answer to this frame's own port. A replayed ACK of a
    connection that has ended gets a reset (RFC 9293 3.10.7.1), which is not
    the answer."""
    port = frame[34:36]
    for _attempt in range(RETRIES):
        if replay_frame is not None:
            sock.sendto(replay_frame, (QEMU_HOST, QEMU_PORT))
        sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
        reply = recv_matching(sock, lambda candidate: candidate[36:38] == port,
                              timeout=RETRY_TIMEOUT_SECS)
        if reply is not None:
            return reply
    return None


def expect_silence(sock: socket.socket, frame: bytes) -> bool:
    sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
    sock.settimeout(SILENCE_TIMEOUT_SECS)
    try:
        reply = sock.recvfrom(2000)[0]
        print("  unexpected reply:", reply.hex())
        return False
    except socket.timeout:
        return True


def do_handshake(sock: socket.socket, client_port: int, client_isn: int,
                 closing_ack: bytes | None = None) -> bool:
    syn = build_tcp_frame(client_port, client_isn, 0, FLAG_SYN)
    reply = send_and_wait(sock, syn, closing_ack)
    if reply is None:
        print("  no SYN-ACK reply")
        return False

    eth_dst, eth_src, ethertype = reply[0:6], reply[6:12], reply[12:14]
    ip = reply[14:34]
    tcp = reply[34:]
    src_port, dst_port, seq, ack, _doff_res, flags = struct.unpack("!HHIIBB", tcp[0:14])

    pseudo = ip[12:16] + ip[16:20] + bytes([0, 6]) + struct.pack("!H", len(tcp))
    syn_ack_ok = (
        eth_dst == CLIENT_MAC and eth_src == SERVER_MAC and
        ethertype == IPV4_ETHERTYPE and
        src_port == SERVER_PORT and dst_port == client_port and
        flags == (FLAG_SYN | FLAG_ACK) and
        ack == client_isn + 1 and
        seq not in SERVER_ISNS.values() and
        checksum_fold(checksum_add(ip)) == 0 and
        checksum_fold(checksum_add(pseudo + tcp)) == 0
    )
    if not syn_ack_ok:
        print("  bad SYN-ACK: src_port=%d dst_port=%d seq=%d ack=%d flags=0x%02x" %
              (src_port, dst_port, seq, ack, flags))
        return False

    SERVER_ISNS[client_port] = seq
    ack_frame = build_tcp_frame(client_port, client_isn + 1, seq_add(seq, 1), FLAG_ACK)
    silent_ok = expect_silence(sock, ack_frame)
    if not silent_ok:
        print("  server replied to the final ACK (should stay silent)")
    return silent_ok


def test_syn_wrong_port_reset(sock: socket.socket) -> bool:
    """A SYN for a port that nobody listens on gets a reset that acknowledges
    it (RFC 9293 3.10.7.1), so that the peer's connect fails at once."""
    frame = build_tcp_frame(40001, 100, 0, FLAG_SYN, server_port=9999)
    reply = send_and_wait(sock, frame)
    if reply is None:
        print("  no reset")
        return False
    src_port, dst_port, seq, ack, _doff_res, flags = \
        struct.unpack("!HHIIBB", reply[34:48])
    ok = ((src_port, dst_port, seq, ack, flags) ==
          (9999, 40001, 0, 101, FLAG_RST | FLAG_ACK))
    if not ok:
        print("  bad reset: seq=%d ack=%d flags=0x%02x" % (seq, ack, flags))
    return ok


def test_syn_bad_checksum_silent(sock: socket.socket) -> bool:
    frame = build_tcp_frame(40002, 200, 0, FLAG_SYN, corrupt_tcp_checksum=True)
    return expect_silence(sock, frame)


def test_data_echo(sock: socket.socket) -> bool:
    seq = HANDSHAKE_CLIENT_ISN + 1
    ack = seq_add(server_isn(HANDSHAKE_CLIENT_PORT), 1)
    frame = build_tcp_frame(HANDSHAKE_CLIENT_PORT, seq, ack, FLAG_ACK | FLAG_PSH,
                            data=DATA_ECHO_PAYLOAD)
    reply = send_and_wait(sock, frame)
    # The kernel acknowledges the data by itself when its reader is slow.
    if reply is not None and len(reply) == 54 and reply[47] == FLAG_ACK:
        reply = recv_matching(
            sock, lambda candidate: candidate[34:38] == reply[34:38] and len(candidate) > 54)
    if reply is None:
        print("  no echo reply")
        return False

    ip = reply[14:34]
    tcp = reply[34:]
    src_port, dst_port, rseq, rack, _doff_res, flags = struct.unpack("!HHIIBB", tcp[0:14])
    rdata = tcp[20:]
    pseudo = ip[12:16] + ip[16:20] + bytes([0, 6]) + struct.pack("!H", len(tcp))
    ok = (
        src_port == SERVER_PORT and dst_port == HANDSHAKE_CLIENT_PORT and
        flags == (FLAG_ACK | FLAG_PSH) and
        rseq == ack and rack == seq + len(DATA_ECHO_PAYLOAD) and
        rdata == DATA_ECHO_PAYLOAD and
        checksum_fold(checksum_add(ip)) == 0 and
        checksum_fold(checksum_add(pseudo + tcp)) == 0
    )
    if not ok:
        print("  bad echo reply: seq=%d ack=%d flags=0x%02x data=%r" %
              (rseq, rack, flags, rdata))
    return ok


def test_close(sock: socket.socket) -> tuple[bool, bytes | None]:
    client_seq = HANDSHAKE_CLIENT_ISN + 1 + len(DATA_ECHO_PAYLOAD)
    server_seq = seq_add(server_isn(HANDSHAKE_CLIENT_PORT), 1 + len(DATA_ECHO_PAYLOAD))

    fin = build_tcp_frame(HANDSHAKE_CLIENT_PORT, client_seq, server_seq,
                          FLAG_FIN | FLAG_ACK)
    # The guest acknowledges our FIN, and then its listener closes too.
    reply = send_and_wait(sock, fin)
    if reply is not None and struct.unpack("!B", reply[47:48])[0] == FLAG_ACK:
        reply = recv_matching(
            sock, lambda candidate: candidate[47] & FLAG_FIN)
    if reply is None:
        print("  no FIN-ACK reply")
        return False, None

    ip = reply[14:34]
    tcp = reply[34:]
    src_port, dst_port, rseq, rack, _doff_res, flags = struct.unpack("!HHIIBB", tcp[0:14])
    pseudo = ip[12:16] + ip[16:20] + bytes([0, 6]) + struct.pack("!H", len(tcp))
    fin_ack_ok = (
        src_port == SERVER_PORT and dst_port == HANDSHAKE_CLIENT_PORT and
        flags == (FLAG_FIN | FLAG_ACK) and
        rseq == server_seq and rack == client_seq + 1 and
        checksum_fold(checksum_add(ip)) == 0 and
        checksum_fold(checksum_add(pseudo + tcp)) == 0
    )
    if not fin_ack_ok:
        print("  bad FIN-ACK: seq=%d ack=%d flags=0x%02x" % (rseq, rack, flags))
        return False, None

    final_ack = build_tcp_frame(HANDSHAKE_CLIENT_PORT, client_seq + 1,
                                server_seq + 1, FLAG_ACK)
    silent_ok = expect_silence(sock, final_ack)
    if not silent_ok:
        print("  server replied to the final closing ACK (should stay silent)")
    # Silence cannot confirm delivery of this ACK. Retain its exact bytes so
    # reconnect can replay it before each bounded SYN attempt if it was lost.
    return silent_ok, final_ack


def recv_matching(sock: socket.socket, predicate, timeout: float = 5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        remaining = max(0.05, deadline - time.monotonic())
        sock.settimeout(remaining)
        try:
            frame = sock.recvfrom(2000)[0]
        except socket.timeout:
            continue
        if len(frame) >= 54 and predicate(frame):
            return frame
    return None


def init_handshake(sock: socket.socket, client_port: int, client_isn: int,
                   late_ack: bool = False):
    syn = build_tcp_frame(client_port, client_isn, 0, FLAG_SYN,
                          server_port=INIT_SERVER_PORT)
    reply = None
    for _attempt in range(RETRIES):
        sock.sendto(syn, (QEMU_HOST, QEMU_PORT))
        reply = recv_matching(
            sock,
            lambda candidate: (
                struct.unpack("!HHIIBB", candidate[34:48])[0] ==
                INIT_SERVER_PORT and
                struct.unpack("!HHIIBB", candidate[34:48])[1] ==
                client_port),
            timeout=RETRY_TIMEOUT_SECS)
        if reply is not None and reply[47] & FLAG_RST:
            # Nobody listens yet: the guest is on its way to listen(2).
            reply = None
            time.sleep(RESET_RETRY_SECS)
        if reply is not None:
            break
    if reply is None:
        return None
    tcp = reply[34:]
    src_port, dst_port, server_seq, ack, _doff_res, flags = \
        struct.unpack("!HHIIBB", tcp[0:14])
    if (src_port != INIT_SERVER_PORT or dst_port != client_port or
            flags != (FLAG_SYN | FLAG_ACK) or ack != client_isn + 1):
        return None
    client_seq = client_isn + 1
    server_next = server_seq + 1
    if late_ack:
        # GitHub issue #876: answer only after the guest has sent its
        # SYN-ACK again a few times, as a peer descheduled on a loaded host
        # does. The late ACK must still complete the accept.
        time.sleep(INIT_LATE_ACK_SECS)
    sock.sendto(build_tcp_frame(client_port, client_seq, server_next, FLAG_ACK,
                                server_port=INIT_SERVER_PORT),
                (QEMU_HOST, QEMU_PORT))
    return [client_port, client_seq, server_next, b""]


def init_send(sock: socket.socket, state, data: bytes) -> bool:
    client_port, client_seq, server_next, _pending = state
    frame = build_tcp_frame(client_port, client_seq, server_next,
                            FLAG_ACK | FLAG_PSH, data=data,
                            server_port=INIT_SERVER_PORT)
    sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
    state[1] = client_seq + len(data)
    return True


def init_close_with_unread_data(sock: socket.socket) -> bool:
    state = init_handshake(sock, 43212, 1300)
    if state is None:
        return False
    init_send(sock, state, b"uv")
    client_port, client_seq, server_seq, _pending = state
    frame = recv_matching(
        sock,
        lambda candidate: len(candidate) >= 54 and
        struct.unpack("!HHIIBB", candidate[34:48]) ==
        (INIT_SERVER_PORT, client_port, server_seq, client_seq, 0x50, FLAG_RST | FLAG_ACK),
        timeout=5.0)
    # The byte that the guest did not read makes its close a reset, as
    # Linux's tcp_close, so there is nothing to acknowledge.
    return frame is not None


def init_listener_queue_reset(sock: socket.socket) -> bool:
    """GitHub issues #1954 and #1953, after the unread-data close.

    The guest's listener has backlog 0, which admits one connection. C1's
    handshake holds that entry for as long as it lasts (#1961), so C2's SYN must get no SYN-ACK
    (#1954), and the guest's evidence requires that it saw and dropped it
    (#1962). Once C1 is queued the
    guest shuts the listener down (SHUT_RD) without accepting C1, and must
    reset it (#1953, Linux inet_csk_listen_stop). It listens again, C3 is
    queued, and the guest's close of the listener must reset C3.
    """
    c1_port, c2_port, c3_port = INIT_QUEUE_CLIENT_PORTS

    def header(frame: bytes):
        return struct.unpack("!HHIIBB", frame[34:48])

    def to_port(port: int):
        return lambda candidate: (header(candidate)[0] == INIT_SERVER_PORT and
                                  header(candidate)[1] == port)

    syn1 = build_tcp_frame(c1_port, 1400, 0, FLAG_SYN,
                           server_port=INIT_SERVER_PORT)
    reply = None
    for _attempt in range(RETRIES):
        sock.sendto(syn1, (QEMU_HOST, QEMU_PORT))
        reply = recv_matching(sock, to_port(c1_port),
                              timeout=RETRY_TIMEOUT_SECS)
        if reply is not None and header(reply)[5] == (FLAG_SYN | FLAG_ACK):
            break
        reply = None
    if reply is None:
        print("  listener queue: C1 got no SYN-ACK")
        return False
    server_next = seq_add(header(reply)[2], 1)
    # GitHub issue #1961: leave C1's handshake open for as long as three
    # SYN-ACKs take (0, 1 and 3 s). C1 holds the one entry all
    # that time, as Linux's request socket does until it expires.
    synacks = 1
    resend_deadline = time.monotonic() + 8.0
    while synacks < 3 and time.monotonic() < resend_deadline:
        frame = recv_matching(sock, to_port(c1_port), timeout=0.5)
        if frame is not None and header(frame)[5] == (FLAG_SYN | FLAG_ACK):
            synacks += 1
    print("  listener queue: C1 SYN-ACKs before C2: %d" % synacks)
    if synacks < 3:
        print("  listener queue: the SYN-ACK was not sent again")
        return False
    # C2's SYN goes out right behind C1's late final ACK: the guest takes
    # C2's SYN while C1 holds the one entry and must drop it
    # (#1954, #1961; the fixture's evidence requires the drop, #1962), and
    # C1's ACK still completes C1 (#876).
    sock.sendto(build_tcp_frame(c2_port, 1500, 0, FLAG_SYN,
                                server_port=INIT_SERVER_PORT),
                (QEMU_HOST, QEMU_PORT))
    sock.sendto(build_tcp_frame(c1_port, 1401, server_next, FLAG_ACK,
                                server_port=INIT_SERVER_PORT),
                (QEMU_HOST, QEMU_PORT))
    c2_answered = False
    c1_reset = False
    deadline = time.monotonic() + 10.0
    while not c1_reset and time.monotonic() < deadline:
        frame = recv_matching(
            sock, lambda c: header(c)[0] == INIT_SERVER_PORT and
            header(c)[1] in (c1_port, c2_port), timeout=0.5)
        if frame is None:
            continue
        _src, dst, seq, _ack, _doff, flags = header(frame)
        if dst == c2_port:
            print("  listener queue: C2 got flags 0x%02x" % flags)
            c2_answered = c2_answered or bool(flags & FLAG_SYN)
        elif flags & FLAG_RST and seq == server_next:
            c1_reset = True
    print("  listener backlog overflow (C2 unanswered): %s" %
          ("FAIL" if c2_answered else "PASS"))
    print("  listener shutdown resets queued C1: %s" %
          ("PASS" if c1_reset else "FAIL"))
    if not c1_reset:
        return False
    third = init_handshake(sock, c3_port, 1600)
    if third is None:
        print("  listener queue: C3 got no SYN-ACK")
        return False
    c3_reset = recv_matching(
        sock, lambda c: to_port(c3_port)(c) and
        bool(header(c)[5] & FLAG_RST) and header(c)[2] == third[2],
        timeout=10.0) is not None
    print("  listener close resets queued C3: %s" %
          ("PASS" if c3_reset else "FAIL"))
    return c3_reset and not c2_answered and init_guest_connects(sock)


# GitHub issue #2379: what the guest's connect names, the host's address and a
# port of it that nobody listens on.
INIT_REFUSED_IP = bytes([192, 168, 20, 1])
INIT_REFUSED_PORT = 7


def init_guest_connects(sock: socket.socket) -> bool:
    """The guest asks by ARP who has this machine's address, sends a SYN to
    the hardware address it is told, and gets a reset: its connect is
    ECONNREFUSED, which /bin/user_payload checks."""
    asked = False
    deadline = time.monotonic() + 30.0
    while time.monotonic() < deadline:
        sock.settimeout(0.5)
        try:
            frame = sock.recvfrom(2000)[0]
        except socket.timeout:
            continue
        if frame[12:14] == ARP_ETHERTYPE and frame[20:22] == b"\x00\x01" and frame[38:42] == INIT_REFUSED_IP:
            asked = frame[0:6] == BROADCAST_MAC and frame[28:32] == SERVER_IP and len(frame) >= 60
            sock.sendto(frame[6:12] + CLIENT_MAC + ARP_ETHERTYPE + frame[14:20] + b"\x00\x02" +
                        CLIENT_MAC + INIT_REFUSED_IP + frame[22:32], (QEMU_HOST, QEMU_PORT))
            continue
        if len(frame) < 54 or frame[36:38] != struct.pack("!H", INIT_REFUSED_PORT):
            continue
        port, _dst, seq, _ack, _doff, flags = struct.unpack("!HHIIBB", frame[34:48])
        sock.sendto(build_tcp_frame(INIT_REFUSED_PORT, 0, seq_add(seq, 1), FLAG_RST | FLAG_ACK,
                                    server_port=port, client_ip=INIT_REFUSED_IP),
                    (QEMU_HOST, QEMU_PORT))
        good = asked and flags == FLAG_SYN and frame[0:6] == CLIENT_MAC and \
            frame[26:30] == SERVER_IP and frame[30:34] == INIT_REFUSED_IP
        print("  the guest's connect asks ARP and sends a SYN: %s" % ("PASS" if good else "FAIL"))
        return good
    print("  the guest's connect: no SYN came")
    return False


def init_script_fixture(sock: socket.socket) -> bool:
    # /bin/user_payload binds 8080, accepts both streams before reading either,
    # reads eight bytes from each, writes conn-B on fd 6 and an HTTP status
    # line on fd 5, then writes a 1461-byte response split by the kernel's
    # deliberate dropped-data-segment fixture.
    # GitHub issue #876: each step names itself, so a stalled guest's
    # capture says whether the peer gave up on a handshake (the guest's
    # accept then waits forever) or on the data exchange.
    print("  init.sh fixture: connecting", flush=True)
    first = init_handshake(sock, INIT_CLIENT_PORTS[0], INIT_CLIENT_ISNS[0])
    if first is None:
        print("  init.sh fixture: handshake A got no SYN-ACK; gave up")
        print("  init.sh connected I/O fixture: FAIL")
        return False
    second = init_handshake(sock, INIT_CLIENT_PORTS[1], INIT_CLIENT_ISNS[1],
                            late_ack=True)
    if second is None:
        print("  init.sh fixture: handshake B got no SYN-ACK; gave up")
        print("  init.sh connected I/O fixture: FAIL")
        return False
    print("  init.sh fixture: both connected; exchanging data", flush=True)
    # The fixture reads A before B. Deliver B first so A's receive syscall
    # must route the nonmatching frame into fd 6's connection buffer, then
    # let A's request arrive and unblock the fixture's first read.
    init_send(sock, second, INIT_SOCKET_B_INPUT)
    time.sleep(0.05)
    init_send(sock, first, DATA_ECHO_PAYLOAD)

    before_long = INIT_SOCKET_B_RESPONSE
    expected_b = before_long + INIT_RX_STALE_READY
    before_unread = INIT_SOCKET_A_RESPONSE + INIT_LARGE_RESPONSE
    expected_a = before_unread + INIT_UNREAD_A
    unread_reply_sent = False
    long_sent = False
    short_sent = False
    received_b = bytearray()
    received_a = bytearray()
    next_b = second[2]
    next_a = first[2]
    fin_b = False
    fin_a = False
    reply_a_sent = False
    fin_sent_b = False
    reset_sent_a = False
    after_fin_b = expected_b + INIT_FIN_TRIGGER_B
    after_reset_a = expected_a + INIT_RESET_TRIGGER_A
    deadline = time.monotonic() + 10.0
    # A is reset, so its close sends no FIN: the reset stands for fin_a.
    while (len(received_b) < len(after_fin_b) or
           len(received_a) < len(after_reset_a) or
           not fin_b or not reset_sent_a) and time.monotonic() < deadline:
        frame = recv_matching(
            sock,
            lambda candidate: (
                struct.unpack("!HHIIBB", candidate[34:48])[0] ==
                INIT_SERVER_PORT and
                struct.unpack("!HHIIBB", candidate[34:48])[1] in
                INIT_CLIENT_PORTS),
            timeout=0.5)
        if frame is None:
            continue
        tcp = frame[34:]
        src_port, dst_port, sequence, _ack, _doff, flags = \
            struct.unpack("!HHIIBB", tcp[:14])
        header_len = (tcp[12] >> 4) * 4
        payload = frame[34 + header_len:]
        if dst_port == INIT_CLIENT_PORTS[1]:
            if sequence == next_b:
                received_b.extend(payload)
                next_b += len(payload)
                if flags & FLAG_FIN:
                    next_b += 1
                    fin_b = True
            sock.sendto(build_tcp_frame(
                dst_port, second[1], next_b, FLAG_ACK,
                server_port=INIT_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
            second[2] = next_b
            if not long_sent and bytes(received_b) == before_long:
                init_send(sock, second, INIT_RX_STALE_LONG)
                long_sent = True
            elif not short_sent and bytes(received_b) == expected_b:
                init_send(sock, second, INIT_RX_STALE_SHORT)
                short_sent = True
        else:
            if sequence == next_a:
                received_a.extend(payload)
                next_a += len(payload)
                if flags & FLAG_FIN:
                    next_a += 1
                    fin_a = True
            sock.sendto(build_tcp_frame(
                dst_port, first[1], next_a, FLAG_ACK,
                server_port=INIT_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
            first[2] = next_a
            if not reply_a_sent and bytes(received_a) == before_unread:
                init_send(sock, first, INIT_BLOCKED_READ_REPLY)
                reply_a_sent = True
            elif (not unread_reply_sent and short_sent and
                  bytes(received_a) == expected_a):
                init_send(sock, second, INIT_UNREAD_B_REPLY)
                unread_reply_sent = True
        # GitHub issue #1793: once both trigger bytes are in, reset A with
        # a bare RST (no ACK flag, RFC 793's <SEQ=SEG.ACK><CTL=RST>), then
        # end B. The fixture is blocked reading B, so B's reader takes A's
        # reset and must route it.
        if (not reset_sent_a and bytes(received_a) == after_reset_a and
                bytes(received_b) == after_fin_b):
            sock.sendto(build_tcp_frame(
                INIT_CLIENT_PORTS[0], first[1], 0, FLAG_RST,
                server_port=INIT_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
            reset_sent_a = True
            sock.sendto(build_tcp_frame(
                INIT_CLIENT_PORTS[1], second[1], next_b, FLAG_FIN | FLAG_ACK,
                server_port=INIT_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
            second[1] += 1
            fin_sent_b = True
    ok = (bytes(received_b) == after_fin_b and
          bytes(received_a) == after_reset_a and reply_a_sent and
          unread_reply_sent and fin_sent_b and reset_sent_a and
          not fin_a)
    if not ok:
        print("  init.sh fixture: 10 s budget ended with A %d/%d bytes "
              "(reply sent=%s, unread reply sent=%s, reset sent=%s, "
              "fin after reset=%s) and B %d/%d bytes (peer fin sent=%s, "
              "fin=%s)" % (
                  len(received_a), len(after_reset_a), reply_a_sent,
                  unread_reply_sent, reset_sent_a, fin_a,
                  len(received_b), len(after_fin_b), fin_sent_b, fin_b))
    if ok:
        ok = init_close_with_unread_data(sock)
        print("  close with unread TCP data: %s" % ("PASS" if ok else "FAIL"))
    if ok:
        ok = init_listener_queue_reset(sock)
    print("  init.sh connected I/O fixture: %s" % ("PASS" if ok else "FAIL"))
    return ok


def raw_http_response(sock: socket.socket, client_port: int, client_isn: int,
                      path: str) -> bytes | None:
    # The bounded boot fixture deliberately drops the first SYN-ACK; the
    # interactive daemon does not. The same retry loop correctly covers both
    # lifecycles without making the interactive test inherit fixture state.
    syn = build_tcp_frame(client_port, client_isn, 0, FLAG_SYN,
                          server_port=HTTP_SERVER_PORT)
    # Only a frame of THIS connection answers the SYN. The concurrent step
    # before this one ends when both of its connections have sent FIN, and
    # the guest may still retransmit a segment of one of them after that --
    # on a slow CI runner it did, and taking that frame as this SYN's reply
    # failed the lane with "bad HTTP SYN-ACK" although the kernel had done
    # nothing wrong. This connection's own reply is still checked in full.
    reply = None
    for _attempt in range(RETRIES):
        sock.sendto(syn, (QEMU_HOST, QEMU_PORT))
        reply = recv_matching(
            sock,
            lambda candidate: struct.unpack("!HH", candidate[34:38]) ==
            (HTTP_SERVER_PORT, client_port),
            timeout=RETRY_TIMEOUT_SECS)
        if reply is not None:
            break
    if reply is None:
        print("  no HTTP SYN-ACK reply")
        return None
    tcp = reply[34:]
    src_port, dst_port, server_seq, ack, _doff_res, flags = struct.unpack(
        "!HHIIBB", tcp[0:14])
    if (src_port != HTTP_SERVER_PORT or dst_port != client_port or
            flags != (FLAG_SYN | FLAG_ACK) or ack != client_isn + 1):
        print("  bad HTTP SYN-ACK: flags=0x%02x ack=%d expected=%d" %
              (flags, ack, client_isn + 1))
        return None

    client_seq = client_isn + 1
    server_next = server_seq + 1
    early_response_frames = []
    sock.sendto(build_tcp_frame(client_port, client_seq, server_next, FLAG_ACK,
                                server_port=HTTP_SERVER_PORT),
                (QEMU_HOST, QEMU_PORT))

    request_parts = (
        f"GET {path} HTTP/1.0\r\n".encode("ascii"),
        b"Host: 192.168.20.2\r\nConnection: close\r\n\r\n",
    )
    for part in request_parts:
        frame = build_tcp_frame(client_port, client_seq, server_next,
                                FLAG_ACK | FLAG_PSH, data=part,
                                server_port=HTTP_SERVER_PORT)
        expected_ack = client_seq + len(part)
        for _attempt in range(RETRIES):
            sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
            ack_frame = recv_matching(
                sock,
                lambda candidate: (
                    struct.unpack("!HHIIBB", candidate[34:48])[0] ==
                    HTTP_SERVER_PORT and
                    struct.unpack("!HHIIBB", candidate[34:48])[1] ==
                    client_port and
                    (struct.unpack("!HHIIBB", candidate[34:48])[5] & FLAG_ACK) and
                    struct.unpack("!HHIIBB", candidate[34:48])[3] >= expected_ack),
                timeout=RETRY_TIMEOUT_SECS)
            if ack_frame is not None:
                break
        else:
            print("  no HTTP request ACK")
            return None
        tcp_header_length = (ack_frame[46] >> 4) * 4
        if len(ack_frame) > 34 + tcp_header_length:
            early_response_frames.append(ack_frame)
        client_seq = expected_ack

    body = bytearray()
    response_end = False
    deadline = time.monotonic() + 10.0
    while not response_end and time.monotonic() < deadline:
        if early_response_frames:
            frame = early_response_frames.pop(0)
        else:
            sock.settimeout(max(0.05, deadline - time.monotonic()))
            try:
                frame = sock.recvfrom(2000)[0]
            except socket.timeout:
                continue
        if len(frame) < 54:
            continue
        src_port, dst_port, sequence, acknowledgment, _doff_res, flags = \
            struct.unpack("!HHIIBB", frame[34:48])
        if src_port != HTTP_SERVER_PORT or dst_port != client_port:
            continue
        tcp_header_length = (frame[46] >> 4) * 4
        payload = frame[34 + tcp_header_length:34 + len(frame) - 34]
        if sequence == server_next:
            body.extend(payload)
            server_next += len(payload)
        if flags & FLAG_FIN:
            if sequence + len(payload) == server_next:
                server_next += 1
                response_end = True
        if payload or (flags & FLAG_FIN):
            sock.sendto(build_tcp_frame(client_port, client_seq, server_next,
                                        FLAG_ACK, server_port=HTTP_SERVER_PORT),
                        (QEMU_HOST, QEMU_PORT))
    if not response_end:
        print("  HTTP response did not close")
        return None
    response = bytes(body)
    return response


def concurrent_http_requests(sock: socket.socket, expected_body: bytes,
                             expected_content_type: str) -> bool:
    """Keep one HTTP worker reading while the listener accepts another."""
    peers = {}
    for index, (client_port, client_isn) in enumerate(
            zip(HTTP_CONCURRENT_CLIENT_PORTS, HTTP_CONCURRENT_CLIENT_ISNS)):
        syn = build_tcp_frame(client_port, client_isn, 0, FLAG_SYN,
                              server_port=HTTP_SERVER_PORT)
        reply = send_and_wait(sock, syn)
        if reply is None or len(reply) < 54:
            print("  no concurrent HTTP SYN-ACK on port %d" % client_port)
            # GitHub issue #2030: show which processes wait where while the
            # listener and the first connection's worker are still there.
            request_postmortem("no concurrent HTTP SYN-ACK")
            return False
        src_port, dst_port, server_seq, acknowledgment, _doff_res, flags = \
            struct.unpack("!HHIIBB", reply[34:48])
        if (src_port != HTTP_SERVER_PORT or dst_port != client_port or
                flags != (FLAG_SYN | FLAG_ACK) or
                acknowledgment != client_isn + 1):
            print("  bad concurrent HTTP SYN-ACK on port %d" % client_port)
            return False
        peers[client_port] = {
            "client_seq": client_isn + 1,
            "server_next": server_seq + 1,
            "body": bytearray(),
            "fin": False,
        }
        sock.sendto(build_tcp_frame(
            client_port, client_isn + 1, server_seq + 1, FLAG_ACK,
            server_port=HTTP_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
        # Let A's accepted child enter read() before opening B. After B's
        # handshake the listener returns to accept() while both workers wait.
        time.sleep(0.25)

    request_a = b"GET / HTTP/1.0\r\nHost: 192.168.20.2\r\n\r\n"
    request_b = request_a
    for client_port, request in ((HTTP_CONCURRENT_CLIENT_PORTS[1], request_b),
                                 (HTTP_CONCURRENT_CLIENT_PORTS[0], request_a)):
        state = peers[client_port]
        # GitHub issue #593: kept for retransmission. The guest leaves a
        # segment unacknowledged when the connection it belongs to is busy
        # on another CPU (tcp_route_received_segment's Busy case) and relies
        # on the sender's TCP to present it again. This peer sent each
        # request exactly once, so one such collision lost the connection's
        # whole response.
        state["request"] = request
        state["request_seq"] = state["client_seq"]
        state["acked"] = False
        state["sent_at"] = time.monotonic()
        sock.sendto(build_tcp_frame(
            client_port, state["client_seq"], state["server_next"],
            FLAG_ACK | FLAG_PSH, data=request,
            server_port=HTTP_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
        state["client_seq"] += len(request)
        if client_port == HTTP_CONCURRENT_CLIENT_PORTS[1]:
            # B arrives while A's child is already waiting in read() and the
            # parent has returned to accept() after B's handshake.
            time.sleep(0.05)

    deadline = time.monotonic() + 10.0
    def is_http_peer_frame(candidate: bytes) -> bool:
        source_port, client_port = struct.unpack("!HH", candidate[34:38])
        return source_port == HTTP_SERVER_PORT and client_port in peers

    retransmit_after = 0.5
    while (not all(state["fin"] for state in peers.values()) and
           time.monotonic() < deadline):
        now = time.monotonic()
        for client_port, state in peers.items():
            if (not state["acked"] and not state["fin"] and
                    now - state["sent_at"] >= retransmit_after):
                state["sent_at"] = now
                state["retransmits"] = state.get("retransmits", 0) + 1
                sock.sendto(build_tcp_frame(
                    client_port, state["request_seq"], state["server_next"],
                    FLAG_ACK | FLAG_PSH, data=state["request"],
                    server_port=HTTP_SERVER_PORT), (QEMU_HOST, QEMU_PORT))
        remaining = max(0.05, min(0.25, deadline - time.monotonic()))
        frame = recv_matching(sock, is_http_peer_frame, timeout=remaining)
        if frame is None:
            continue
        source_port, client_port, sequence, acknowledged, _doff_res, flags = \
            struct.unpack("!HHIIBB", frame[34:48])
        if source_port != HTTP_SERVER_PORT or client_port not in peers:
            continue
        state = peers[client_port]
        if (flags & FLAG_ACK) != 0 and acknowledged == state["client_seq"]:
            state["acked"] = True
        total_len = struct.unpack("!H", frame[16:18])[0]
        tcp_header_len = (frame[46] >> 4) * 4
        tcp_end = 14 + total_len
        payload = frame[34 + tcp_header_len:tcp_end]
        in_order = sequence == state["server_next"]
        if in_order:
            state["body"].extend(payload)
            state["server_next"] += len(payload)
        if (flags & FLAG_FIN) != 0:
            if in_order:
                state["server_next"] += 1
                state["fin"] = True
        if payload or (flags & FLAG_FIN):
            sock.sendto(build_tcp_frame(
                client_port, state["client_seq"], state["server_next"],
                FLAG_ACK, server_port=HTTP_SERVER_PORT),
                (QEMU_HOST, QEMU_PORT))

    ok = True
    for client_port, state in peers.items():
        response = bytes(state["body"])
        separator = response.find(b"\r\n\r\n")
        header = response[:separator].decode("iso-8859-1") if separator >= 0 else ""
        body = response[separator + 4:] if separator >= 0 else b""
        content_type = ""
        for line in header.split("\r\n"):
            if line.lower().startswith("content-type:"):
                content_type = line.split(":", 1)[1].strip().lower()
                break
        passed = (state["fin"] and header.startswith("HTTP/1.") and
                  " 200 " in header.split("\r\n", 1)[0] and
                  body == expected_body and
                  content_type == expected_content_type)
        print("  concurrent HTTP fd for port %-5d: %s" %
              (client_port, "PASS" if passed else "FAIL"))
        if not passed:
            print("    response bytes=%d fin=%s type=%s retransmits=%d" %
                  (len(response), state["fin"], content_type,
                   state.get("retransmits", 0)))
        ok = ok and passed
    if not ok:
        request_postmortem("concurrent HTTP step failed")
    return ok


def http_request(sock: socket.socket, client_port: int, client_isn: int,
                 path: str, expected_body: bytes,
                 expected_content_type: str) -> bool:
    response = raw_http_response(sock, client_port, client_isn, path)
    if response is None:
        return False
    separator = response.find(b"\r\n\r\n")
    header = response[:separator].decode("iso-8859-1") if separator >= 0 else ""
    actual_body = response[separator + 4:] if separator >= 0 else b""
    content_type = ""
    for line in header.split("\r\n"):
        if line.lower().startswith("content-type:"):
            content_type = line.split(":", 1)[1].strip().lower()
            break
    ok = (actual_body == expected_body and
          content_type == expected_content_type)
    print("  HTTP GET %-11s body+type:       %s" %
          (path, "PASS" if ok else "FAIL"))
    if not ok:
        print("  expected content type:", expected_content_type)
        print("  actual content type:  ", content_type)
        print("  expected body bytes:  ", len(expected_body))
        print("  actual body bytes:    ", len(actual_body))
    return ok


def http_window_of_old_segment(sock: socket.socket) -> bool:
    """GitHub issue #1957: a window counts from the ACK that it came with.

    The peer takes WINDOW_BYTES of the response, sends an ACK behind its
    request, and then the request again, which now acknowledges those bytes and
    says that the window is closed. The segment is older than the last one, so
    a guest that only looks at sequence numbers keeps the open window, counts
    it from the new ACK, and sends more than the peer has room for.
    """
    port = WINDOW_CLIENT_PORT

    def of_guest(frame: bytes) -> bool:
        return struct.unpack("!HH", frame[34:38]) == (HTTP_SERVER_PORT, port)

    def payload_of(frame: bytes) -> bytes:
        ip_length = struct.unpack("!H", frame[16:18])[0]
        return frame[34 + (frame[46] >> 4) * 4:14 + ip_length]

    def exchange(frame: bytes, wanted):
        for _attempt in range(RETRIES):
            sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
            reply = recv_matching(sock, lambda c: of_guest(c) and wanted(c),
                                  timeout=RETRY_TIMEOUT_SECS)
            if reply is not None:
                return reply
        return None

    def segment(seq: int, ack: int, flags: int, window: int, data: bytes = b"") -> bytes:
        return build_tcp_frame(port, seq, ack, flags, data=data,
                               server_port=HTTP_SERVER_PORT, window=window)

    request = b"GET / HTTP/1.0\r\n\r\n"
    start = WINDOW_CLIENT_ISN + 1
    end = start + len(request)
    syn_ack = exchange(segment(WINDOW_CLIENT_ISN, 0, FLAG_SYN, WINDOW_BYTES),
                       lambda c: c[47] == FLAG_SYN | FLAG_ACK)
    if syn_ack is None:
        print("  window of an old segment: no SYN-ACK")
        return False
    server_next = seq_add(struct.unpack("!I", syn_ack[38:42])[0], 1)
    sock.sendto(segment(start, server_next, FLAG_ACK, WINDOW_BYTES),
                (QEMU_HOST, QEMU_PORT))
    first = exchange(segment(start, server_next, FLAG_ACK | FLAG_PSH,
                             WINDOW_BYTES, request),
                     lambda c: len(payload_of(c)) != 0)
    if first is None or len(payload_of(first)) != WINDOW_BYTES:
        print("  window of an old segment: the first bytes do not fill the window")
        return False
    taken = seq_add(server_next, WINDOW_BYTES)
    sock.sendto(segment(end, server_next, FLAG_ACK, WINDOW_BYTES),
                (QEMU_HOST, QEMU_PORT))
    sock.sendto(segment(start, taken, FLAG_ACK | FLAG_PSH, 0, request),
                (QEMU_HOST, QEMU_PORT))
    # The first bytes may come once more; what lies behind them may not. A
    # question about the closed window has no bytes.
    beyond = recv_matching(
        sock, lambda c: of_guest(c) and len(payload_of(c)) != 0 and
        struct.unpack("!I", c[38:42])[0] == taken, timeout=1.0)
    sock.sendto(segment(end, taken, FLAG_RST | FLAG_ACK, 0),
                (QEMU_HOST, QEMU_PORT))
    print("  HTTP window of an old segment:      %s" %
          ("PASS" if beyond is None else "FAIL"))
    return beyond is None


def send_until_reply(sock: socket.socket, frame: bytes, check) -> bool:
    for _attempt in range(RETRIES):
        sock.sendto(frame, (QEMU_HOST, QEMU_PORT))
        sock.settimeout(RETRY_TIMEOUT_SECS)
        try:
            reply, _addr = sock.recvfrom(2000)
        except socket.timeout:
            continue
        if check(reply):
            return True
    return False


def main() -> int:
    phase_note("peer", "begin")
    sock = CheckedSocket(socket.socket(socket.AF_INET, socket.SOCK_DGRAM), LEDGER)
    sock.bind((QEMU_HOST, LOCAL_PORT))
    sock.settimeout(RETRY_TIMEOUT_SECS)

    if (NETWORK_READY_FILE is not None and
            not wait_for_marker(NETWORK_READY_FILE, "kernel network link")):
        print("  the kernel never announced its network link, so there was "
              "nothing to probe")
        sock.close()
        return 1

    arp_ok = send_until_reply(sock, build_arp_request(SERVER_IP), check_arp_reply)
    print("  who-has 192.168.20.2 (ours):        %s" % ("PASS" if arp_ok else "FAIL"))

    icmp_ok = False
    if arp_ok:
        payload = b"kernel-icmp-echo-0123456789"
        ident, seq = 0x2237, 1
        icmp_ok = send_until_reply(
            sock, build_icmp_echo(payload, ident, seq),
            lambda r: check_icmp_reply(r, payload, ident, seq))
    print("  ping 192.168.20.2 (ours):           %s" % ("PASS" if icmp_ok else "FAIL"))

    # kernel_tcp_echo_check() runs once ICMP has replied, so every TCP step
    # below depends on the two above.
    ok_wrong_port = (icmp_ok if FAST_MODE else
                     icmp_ok and test_syn_wrong_port_reset(sock))
    wrong_port_result = "SKIP (fast shell mode)" if FAST_MODE else (
        "PASS" if ok_wrong_port else "FAIL")
    print("  SYN to a port of nobody (reset):    %s" % wrong_port_result)

    ok_bad_csum = (ok_wrong_port if FAST_MODE else
                   ok_wrong_port and test_syn_bad_checksum_silent(sock))
    bad_csum_result = "SKIP (fast shell mode)" if FAST_MODE else (
        "PASS" if ok_bad_csum else "FAIL")
    print("  SYN with bad TCP checksum (silent): %s" % bad_csum_result)

    phase_note("echo", "begin")
    ok_handshake = ok_bad_csum and do_handshake(
        sock, HANDSHAKE_CLIENT_PORT, HANDSHAKE_CLIENT_ISN)
    print("  three-way handshake:                %s" % ("PASS" if ok_handshake else "FAIL"))

    ok_echo = ok_handshake and test_data_echo(sock)
    print("  data echo:                          %s" % ("PASS" if ok_echo else "FAIL"))

    ok_close, closing_ack = test_close(sock) if ok_echo else (False, None)
    print("  connection close:                   %s" % ("PASS" if ok_close else "FAIL"))

    ok_reconnect = ok_close and do_handshake(
        sock, RECONNECT_CLIENT_PORT, RECONNECT_CLIENT_ISN, closing_ack)
    print("  reconnect after close:              %s" % ("PASS" if ok_reconnect else "FAIL"))

    phase_note("echo", "passed" if ok_reconnect else "failed")
    http_ok = False
    if ok_reconnect:
        # The echo fixture and /bin/user_payload use different listeners.
        # On a slow runner the latter can start more than the handshake's
        # bounded retry window after echo finishes, so wait for its UART
        # announcement before spending those retries.
        if (INIT_READY_FILE is not None and
                not wait_for_marker(INIT_READY_FILE,
                                    "init.sh socket listener")):
            print("  init.sh never announced its socket listener, so there "
                  "was nothing to connect to")
            sock.close()
            return 1
        phase_note("init-connected", "begin")
        init_ok = init_script_fixture(sock)
        phase_note("init-connected", "passed" if init_ok else "failed")
        print("  waiting for HTTP daemon listener")
        for _attempt in range(60):
            try:
                sock.settimeout(0.25)
                frame = sock.recvfrom(2000)[0]
                # No packet is expected here; discard stale dgram frames.
                del frame
            except socket.timeout:
                break
        # Then wait for the guest to say the persistent listener exists,
        # rather than assuming the drain above outlasted the boot.
        if DAEMON_READY_FILE is not None:
            if not wait_for_marker(DAEMON_READY_FILE, "HTTP daemon listener"):
                print("  the guest never announced its HTTP listener, so "
                      "there was nothing to request from")
                sock.close()
                return 1
        phase_note("fixture-http", "begin")
        root_body = HTTP_ASSETS[0][1].read_bytes()
        concurrent_http_ok = init_ok and concurrent_http_requests(
            sock, root_body, "text/html")
        http_ok = concurrent_http_ok and all(
            http_request(sock, port, isn, "/", root_body, "text/html")
            for port, isn in zip(HTTP_FIXTURE_CLIENT_PORTS, HTTP_FIXTURE_CLIENT_ISNS)
        )

        phase_note("fixture-http", "passed" if http_ok else "failed")

    normal_ok = ok_reconnect and http_ok
    if (normal_ok and INTERACTIVE_READY_FILE is not None):
        if not wait_for_marker(INTERACTIVE_READY_FILE, "init-managed HTTPd"):
            print("  init-managed HTTPd never became ready")
            sock.close()
            return 1
        if HTTPD_IDLE_SECONDS > 0:
            phase_note("httpd-idle", "begin")
            print("  leaving HTTPd idle for %.0fs:              TEST" %
                  HTTPD_IDLE_SECONDS)
            guard_httpd_peer(HTTPD_IDLE_SECONDS + 2.0)
            time.sleep(HTTPD_IDLE_SECONDS)
            phase_note("httpd-idle", "end")
        phase_note("interactive-arp", "begin")
        guard_httpd_peer(12.0)
        arp_ok = send_until_reply(
            sock, build_arp_request(SERVER_IP), check_arp_reply)
        print("  ARP while HTTPd is listening:       %s" %
              ("PASS" if arp_ok else "FAIL"))
        phase_note("interactive-arp", "passed" if arp_ok else "failed")
        interactive_ok = arp_ok
        if interactive_ok:
            for (path, source, mime), port, isn in zip(
                    HTTP_ASSETS, HTTP_CLIENT_PORTS, HTTP_CLIENT_ISNS):
                phase_note("interactive-http:" + path, "begin")
                guard_httpd_peer(12.0)
                if not http_request(
                        sock, port, isn, path, source.read_bytes(), mime):
                    phase_note("interactive-http:" + path, "failed")
                    interactive_ok = False
                    break
                phase_note("interactive-http:" + path, "passed")
        if interactive_ok:
            phase_note("interactive-window", "begin")
            guard_httpd_peer(12.0)
            interactive_ok = http_window_of_old_segment(sock)
            phase_note("interactive-window",
                       "passed" if interactive_ok else "failed")
        phase_note("peer", "passed" if interactive_ok else "failed")
        sock.close()
        return 0 if interactive_ok else 1

    phase_note("peer", "passed" if normal_ok else "failed")
    sock.close()
    return 0 if normal_ok else 1


if __name__ == "__main__":
    sys.exit(LEDGER.finish(main()))
