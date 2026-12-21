#!/usr/bin/env python3
"""Controls for check_uart_wait_deadline.py (#1966)."""

import sys
from pathlib import Path

from check_uart_wait_deadline import problems, verdicts_in
from pass_line import report_pass

SCRIPTS = Path(__file__).resolve().parent

# The D2858/D2863 shape: a whole boot read against one fixed mark.
PLANTED = """\
def boot(stream):
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        data = os.read(stream.fileno(), 4096)
        if b"ready" in data:
            return True
    return False
"""

# The same mark checked from inside a `while True` body.
PLANTED_BODY = """\
def boot(port):
    deadline = time.monotonic() + 90
    while True:
        chunk = port.read(4096)
        now = time.monotonic()
        if now >= deadline:
            return False
"""

RENEWS = """\
def boot(stream):
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        data = stream.recv(4096)
        if data:
            deadline = time.monotonic() + 90
"""

RENEWS_BODY = """\
def boot(port):
    last = time.monotonic()
    while True:
        chunk = port.read(4096)
        now = time.monotonic()
        if chunk:
            last = now
        elif now - last > 30:
            return False
"""

INACTIVITY = """\
def boot(stream):
    wait = InactivityDeadline(time.monotonic(), 90)
    while not wait.expired(time.monotonic()):
        data = os.read(stream.fileno(), 4096)
        wait.output(time.monotonic())
"""

MARKED = """\
def drain(stream):
    deadline = time.monotonic() + 1
    # fixed-deadline: one second drain after the verdict
    while time.monotonic() < deadline:
        stream.read(4096)
"""

NO_READ = """\
def settle():
    deadline = time.monotonic() + 1
    while time.monotonic() < deadline:
        time.sleep(0.1)
"""

CASES = (
    ("planted fixed whole-boot deadline", PLANTED, True),
    ("planted fixed deadline checked in the body", PLANTED_BODY, True),
    ("marker without a reason", MARKED.replace(
        "one second drain after the verdict", ""), True),
    ("marker two lines above", MARKED.replace(
        "    # fixed-deadline", "    # fixed-deadline").replace(
        "\n    while", "\n    pass\n    while"), True),
    ("renewal in the loop", RENEWS, False),
    ("renewal checked in the body", RENEWS_BODY, False),
    ("InactivityDeadline", INACTIVITY, False),
    ("reviewed marker with a reason", MARKED, False),
    ("clock loop without a read", NO_READ, False),
)

# Drivers that renew on output themselves (#620, #1554, #1958) must be
# recognized as renewing, not pass by a marker; each keeps at least this.
RECOGNIZED = {
    "run_kernel_uart_driver.py": "renews",
    "run_kernel_ddb_driver.py": "renews",
    "kernel_net_test.py": "renews",
    "await_log_line.py": "renews",
    "run_kernel_crash_console.py": "inactivity",
    "run_kernel_churn.py": "inactivity",
    "run_kernel_dma_qemutest.py": "inactivity",
    "run_kernel_invariant_qemutest.py": "inactivity",
}


def main():
    for label, source, refused in CASES:
        if bool(problems(source)) != refused:
            print(f"FAIL uart-wait-deadline control: {label}", file=sys.stderr)
            return 1
    for name, verdict in RECOGNIZED.items():
        found = [v for _, v in verdicts_in((SCRIPTS / name).read_text())]
        if verdict not in found or "fixed" in found:
            print(f"FAIL uart-wait-deadline: {name} is not recognized as "
                  f"{verdict} ({found})", file=sys.stderr)
            return 1
    report_pass("uart-wait-deadline controls",
                "planted fixed deadlines refused; renewing drivers recognized",
                cases=len(CASES), drivers=len(RECOGNIZED))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
