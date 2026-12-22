#!/usr/bin/env python3
"""Controls for the bounded-gdb check, in both directions."""

import pathlib
import shutil
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass

REPO = pathlib.Path(__file__).resolve().parent.parent
CHECK = "check_gdb_bounded.py"
CASES = CaseCount()

GDB = "gdb-multiarch -q -" + "batch"
SAME_LINE = f'timeout 600 {GDB} "$ELF" -x check.py\n'
CONTINUED = f'timeout 600 \\\n    {GDB} "$ELF" -x check.py\n'
BARE = f'{GDB} "$ELF" -x check.py\n'
COMMENTED = f'# {GDB} is how this used to run\ntimeout 60 {GDB} "$ELF"\n'
NO_PROGRESS = f'timeout "$TIMEOUT_SECS" {GDB} "$ELF" -x check.py\n'
NO_PROGRESS_CONTINUED = f'timeout "${{TIMEOUT_SECS}}" \\\n    {GDB} "$ELF"\n'
OWN_BOUND = f'timeout "${{GDB_BATCH_TIMEOUT:-600}}" {GDB} "$ELF" -x check.py\n'
BARE_NX = BARE.replace("-q ", "-q -nx ")

# GitHub issue #1832: gdb's own words when `timeout` ends it in `continue`.
GDB_LOG = ("Breakpoint 1 at 0x4005efa0: file process.tkb, line 5449.\n"
           "Cannot execute this command while the target is running.\n")


def bound_report(command):
    """gdb_bound_expired's status and report for a real command's status."""
    CASES.note()
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "gdb.log").write_text(GDB_LOG)
        (root / "uart.log").write_text("boot\npage contention: ok\n")
        done = subprocess.run(
            ["bash", "-c", '. "$1"; status=0; ' + command +
             ' || status=$?; gdb_bound_expired probe "$status" 0.1 gdb.log uart.log',
             "bash", str(REPO / "scripts" / "gdb_bound.sh")],
            cwd=root, capture_output=True, text=True)
        return done.returncode, done.stderr


def run(body):
    CASES.note()
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "scripts").mkdir()
        for name in (CHECK, "pass_line.py"):
            shutil.copy(REPO / "scripts" / name, root / "scripts" / name)
        (root / "scripts" / "run_kernel_probe.sh").write_text(body)
        done = subprocess.run(
            [sys.executable, f"scripts/{CHECK}"], cwd=root,
            capture_output=True, text=True,
            env={"PATH": "/usr/bin:/bin",
                 "PYTHONPATH": str(root / "scripts")})
        return done.returncode


def main():
    failures = []
    if run(SAME_LINE) != 0:
        failures.append("gdb under timeout on its own line was refused")
    if run(CONTINUED) != 0:
        failures.append("gdb under a continued timeout was refused")
    if run(COMMENTED) != 0:
        failures.append("a comment naming gdb was held to the rule")
    if run(BARE) == 0:
        failures.append("an unbounded gdb passed")
    if run(BARE_NX) == 0:
        failures.append("an unbounded gdb with another flag before -batch passed")
    if run(NO_PROGRESS) == 0 or run(NO_PROGRESS_CONTINUED) == 0:
        failures.append("gdb under the lane's silent-guest budget passed (#1832)")
    if run(OWN_BOUND) != 0:
        failures.append("gdb under its own bound was refused")
    status, report = bound_report("timeout 0.1 sleep 60")
    if (status != 0 or "bound of 0.1s expired" not in report or
            "Breakpoint 1 at 0x4005efa0" not in report or
            "page contention: ok" not in report):
        failures.append("an expired gdb bound was not named (#1832): " + report)
    status, report = bound_report("false")
    if status == 0 or report:
        failures.append("a gdb that failed on its own was called an expired bound")
    if failures:
        for line in failures:
            print(f"FAIL gdb-bounded controls: {line}", file=sys.stderr)
        return 1
    report_pass("gdb-bounded controls",
                f"{CASES.ran} cases -- gdb under timeout, on its line or a "
                "continued one, passes; comments are ignored; an unbounded "
                "gdb and one under the lane's silent-guest budget are refused; "
                "an expired bound is named, another gdb failure is not", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
