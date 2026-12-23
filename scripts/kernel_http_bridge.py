#!/usr/bin/env python3
"""Bridge host HTTP connections to Takibi's UDP-framed Ethernet peer.

A browser opens connections it may never use: a speculative one that stays
silent, and several at once for a page and its images. Each accepted
connection therefore has its own thread, and a silent one holds up nobody.
The guest side stays one request at a time, because the Ethernet peer is one
socket that waits for one connection's frames.
"""

import socket
import sys
import threading

import kernel_net_test as peer

# How long a connection may stay silent before the bridge closes it.
CLIENT_TIMEOUT_SECS = 60.0


def receive_request(connection: socket.socket) -> bytes:
    request = bytearray()
    while b"\r\n\r\n" not in request and len(request) < 16384:
        part = connection.recv(4096)
        if not part:
            break
        request.extend(part)
    return bytes(request)


def request_path(request: bytes) -> str | None:
    first_line = request.split(b"\r\n", 1)[0].split()
    if len(first_line) != 3 or first_line[0] != b"GET":
        return None
    try:
        return first_line[1].decode("ascii").split("?", 1)[0]
    except UnicodeDecodeError:
        return None


class Bridge:
    def __init__(self, ethernet: socket.socket) -> None:
        self.ethernet = ethernet
        self.guest = threading.Lock()
        self.connection_number = 0

    def fetch(self, path: str) -> bytes | None:
        with self.guest:
            client_port = 44000 + (self.connection_number % 1000)
            client_isn = 10000 + (self.connection_number % 4_000_000) * 1000
            self.connection_number += 1
            return peer.raw_http_response(
                self.ethernet, client_port, client_isn, path)

    def serve(self, connection: socket.socket) -> None:
        with connection:
            try:
                connection.settimeout(CLIENT_TIMEOUT_SECS)
                request = receive_request(connection)
                if not request:
                    return
                path = request_path(request)
                if path is None:
                    connection.sendall(b"HTTP/1.0 400 Bad Request\r\n\r\n")
                    return
                response = self.fetch(path)
                if response is None:
                    response = b"HTTP/1.0 502 Bad Gateway\r\n\r\n"
                connection.sendall(response)
            except OSError as error:
                # The browser closed or never used this connection.
                print(f"HTTP bridge: connection dropped: {error}", flush=True)


def main() -> int:
    if len(sys.argv) not in (4, 5):
        print("usage: kernel_http_bridge.py QEMU_UDP PEER_UDP HOST_TCP [ADDRESS]",
              file=sys.stderr)
        return 2
    qemu_port, peer_port, host_port = map(int, sys.argv[1:4])
    # Loopback unless asked: the page is for this machine only.
    address = sys.argv[4] if len(sys.argv) == 5 else peer.QEMU_HOST
    ethernet = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ethernet.bind((peer.QEMU_HOST, peer_port))
    ethernet.settimeout(peer.RETRY_TIMEOUT_SECS)
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((address, host_port))
    listener.listen(8)
    print(f"HTTP bridge listening on {address}:{host_port}", flush=True)

    bridge = Bridge(ethernet)
    while True:
        connection, _address = listener.accept()
        threading.Thread(target=bridge.serve, args=(connection,),
                         daemon=True).start()


if __name__ == "__main__":
    raise SystemExit(main())
