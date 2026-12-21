#!/usr/bin/env python3
"""A load probe still runs after a board-lease wait whose got line is missing.

GitHub issues #1943 and #1981: both failing #1799 runs of hwcheck-load-rpi5
held "[lease] waiting for rpi5: ..." and no "[lease] got" line (#1944).
lease_wait.lease_pending() then stayed true, so the 1 s settle wait in
run_kernel_churn.shell_resync restarted its deadline forever on a board idle
at its prompt, and run_kernel_load.probe_conditions never sent its probe.
This replays that transcript shape into the real probe_conditions over a pty
with a fake board that answers every line: the probe must be sent and parsed
within a bound. The second case appends a got line, which passed before the
fix, so a broken fake board cannot make the first case pass or fail alone.
A pty is why this is a slowcheck member, not a check_* one.
"""

import os
import pty
import sys
import threading
import time
import tty

from pass_line import report_pass
import run_kernel_churn as churn
import run_kernel_load as load

BOUND = 8.0

# Excerpt of evidence/1799-2026-12-20/hwload1-artifacts/load-transcript.log,
# the holder line generalized: the board wait, then the shell's readiness.
# A str, encoded: recorded transcript text, not a line the driver waits for
# (check_kernel_log_expectations.py reads b"..." literals as waits).
RECORDED = (
    "[lease] waiting for rpi5: s running kernelcheck-rpi5 since 07:53:51 (pid 1)\n"
    "persistent server: listener ready port=8080\r\n"
    "/bin/sh: can't access tty; job control turned off\r\r\n"
    " # \x1b[6n\r\n"
    "interactive shell: uart blocked\r\n"
    "\r\r\n # \x1b[6n"
).encode("ascii")


def replay(prefix):
    master, slave = pty.openpty()
    tty.setraw(slave)

    def board():
        buf = b""
        while True:
            try:
                buf += os.read(slave, 4096)
            except OSError:
                return
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                out = line + b"\r\n"
                if b"load-probe" in line:
                    out += b"on\r\n4680\r\n30900\r\nload-probe-42\r\n"
                os.write(slave, out + b" # ")

    threading.Thread(target=board, daemon=True).start()
    session = churn.Session(0, master)
    session.transcript.extend(prefix)
    result = {}
    worker = threading.Thread(
        target=lambda: result.setdefault("r", load.probe_conditions(session, True)),
        daemon=True)
    started = time.monotonic()
    worker.start()
    worker.join(BOUND)
    return (None if worker.is_alive() else result.get("r")), time.monotonic() - started


def main():
    problems = []
    cases = (("no got line (#1943)", RECORDED),
             ("got line", RECORDED + b"\n[lease] got rpi5\n"))
    for name, prefix in cases:
        answer, took = replay(prefix)
        if answer != ("on", 4680, 30900):
            problems.append(f"{name}: probe_conditions gave {answer!r} after {took:.1f}s "
                            f"(bound {BOUND:g}s)")
    if problems:
        print("FAIL lease-wait replay:")
        for problem in problems:
            print(f"  {problem}")
        return 1
    report_pass("lease-wait replay",
                "a load probe after a board wait is sent and parsed with or without "
                "the got line", cases=len(cases))
    return 0


if __name__ == "__main__":
    sys.exit(main())
