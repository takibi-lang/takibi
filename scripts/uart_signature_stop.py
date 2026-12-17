#!/usr/bin/env python3
"""Stop a reverted race-window run at its signature (GitHub issue #1802).

usage: uart_signature_stop.py LOG REGEX MARKER WATCH_PID KILL_PID...

Follows LOG, a UART capture that is still being written. When a complete
line matches the extended regex REGEX, it writes that line to MARKER and
sends SIGTERM to every KILL_PID. It returns when WATCH_PID (the UART driver)
has exited, whether or not the line came.

A reverted race-window kernel exists to show its signature line. Once the
line is out, the rest of the ordinary suite adds nothing to that verdict;
the run is stopped and still counts as failed. A run whose signature never
appears is never stopped here, so it ends exactly as before.
"""

import os
import re
import signal
import sys
import time


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def matching_line(data: bytes, pattern: "re.Pattern[str]"):
    for raw in data.split(b"\n")[:-1]:
        line = raw.decode("ascii", errors="replace").replace("\r", "")
        if pattern.search(line):
            return line
    return None


def main() -> int:
    if len(sys.argv) < 6:
        raise SystemExit(__doc__.strip().splitlines()[2])
    log, regex, marker = sys.argv[1:4]
    watch = int(sys.argv[4])
    kills = [int(pid) for pid in sys.argv[5:]]
    pattern = re.compile(regex)
    offset = 0
    pending = b""
    while True:
        running = alive(watch)
        try:
            with open(log, "rb") as capture:
                capture.seek(offset)
                chunk = capture.read()
        except FileNotFoundError:
            chunk = b""
        offset += len(chunk)
        pending += chunk
        line = matching_line(pending, pattern)
        if line is not None:
            with open(marker, "w", encoding="ascii") as out:
                out.write(line + "\n")
            for pid in kills:
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
            return 0
        pending = pending[pending.rfind(b"\n") + 1:]
        if not running:
            return 0
        time.sleep(0.2)


if __name__ == "__main__":
    sys.exit(main())
