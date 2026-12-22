"""Bound a nested lease-taking make by guest time, not by its lease queue.

GitHub issue #1967: a control's nested `make _kernelcheck-production-qemu`
queues for vCPUs (scripts/vcpu_lease_run.sh) and for land.lock before any
guest runs, and a wall-clock bound around it counted that queue as boot time:
five worker slowchecks failed at 60 s behind other lanes and passed alone.
GitHub issue #1977 made this the one shared shape, and
scripts/check_wallclock_lease_make.py refuses a wall-clock timeout around a
lease-taking make anywhere else.

The planted runner appends "start" to MARKS once its lease is granted (it
runs only then) and "end" when it exits; `runner_marks(marks)` gives the
shell prologue that does both. The guest budget ticks only while a runner
has started and not ended. A runner that never ends (a guest nothing can
kill) still fails at the guest budget. The queue is bounded separately by
QUEUE_CAP and reported apart.
"""

import os
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GUEST_BUDGET = 60.0
# Longer than the two waits it covers, each with its own bound: a land
# (7200 s, resource_lease.sh, GitHub issue #2006) and then the vCPUs (2700 s).
QUEUE_CAP = 9900.0


def runner_marks(marks):
    """Shell lines a planted runner starts with: mark start, mark end on exit."""
    return f"echo start >> {marks}; trap 'echo end >> {marks}' EXIT\n"


def supervised(cmd, marks, guest_budget=GUEST_BUDGET, queue_cap=QUEUE_CAP, cwd=ROOT):
    """Run CMD; return (status, guest_seconds, queued_seconds).

    status is None when CMD was killed for overrunning either bound."""
    started = last = time.monotonic()
    guest = 0.0
    proc = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    while True:
        try:
            status = proc.wait(timeout=0.1)
        except subprocess.TimeoutExpired:
            status = None
        now = time.monotonic()
        try:
            words = Path(marks).read_text(encoding="ascii").split()
        except FileNotFoundError:
            words = []
        if words.count("start") > words.count("end"):
            guest += now - last
        last = now
        if status is not None:
            return status, guest, now - started - guest
        if guest >= guest_budget or now - started - guest >= queue_cap:
            os.killpg(proc.pid, 9)
            proc.wait()
            return None, guest, now - started - guest
