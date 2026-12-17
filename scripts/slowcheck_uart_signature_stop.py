#!/usr/bin/env python3
"""Controls for scripts/uart_signature_stop.py (GitHub issue #1802).

A reverted race-window run is stopped when its signature line appears.
The positive control writes the signature into a growing log and requires
the stand-in guest to be killed and the line recorded. The negative control
writes no signature and requires the stand-in guest to be left alone and the
watcher to return once the driver has gone, so a reverted run without its
signature still runs to its own end and fails there. A partial line must not
match before its newline arrives.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pass_line import report_pass  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
STOP = ROOT / "scripts" / "uart_signature_stop.py"
SIGNATURE = "^oops: activity=start-on-owned-stack$"


def run(lines, partial=b""):
    with tempfile.TemporaryDirectory() as scratch:
        log = Path(scratch) / "uart.log"
        marker = Path(scratch) / "stop.line"
        log.write_bytes(b"")
        driver = subprocess.Popen(["sleep", "30"])
        guest = subprocess.Popen(["sleep", "30"])
        watcher = subprocess.Popen([sys.executable, "-I", str(STOP), str(log),
                                    SIGNATURE, str(marker), str(driver.pid),
                                    str(guest.pid)])
        with open(log, "ab") as out:
            for line in lines:
                out.write(line)
                out.flush()
                time.sleep(0.1)
            out.write(partial)
            out.flush()
        time.sleep(1.0)
        guest_alive = guest.poll() is None
        driver.kill()
        driver.wait()
        watcher.wait(timeout=10)
        guest.kill()
        guest.wait()
        recorded = marker.read_text(encoding="ascii") if marker.exists() else ""
        return guest_alive, recorded


def main() -> int:
    failures = []
    controls = 3
    alive, recorded = run([b"boot\r\n", b"oops: activity=start-on-owned-stack\r\n",
                           b"more\n"])
    if alive or recorded != "oops: activity=start-on-owned-stack\n":
        failures.append(f"signature did not stop the run (alive={alive}, line={recorded!r})")
    alive, recorded = run([b"boot\n", b"oops: activity=other\n"])
    if not alive or recorded:
        failures.append(f"a run without its signature was stopped (line={recorded!r})")
    alive, recorded = run([b"boot\n"], partial=b"oops: activity=start-on-owned-stack")
    if not alive or recorded:
        failures.append("a partial line without its newline was taken as the signature")
    if failures:
        for failure in failures:
            print("FAIL uart-signature-stop: " + failure, file=sys.stderr)
        return 1
    report_pass("uart-signature-stop", "signature stops the run; no signature and a partial line do not",
                controls=controls)
    return 0


if __name__ == "__main__":
    sys.exit(main())
