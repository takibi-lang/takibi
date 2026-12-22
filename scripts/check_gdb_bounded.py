#!/usr/bin/env python3
"""Every gdb a lane runner starts is bounded from outside.

A lane runner that starts `gdb-multiarch -q -batch` waits for it to exit.
gdb waiting in `continue` for a stop that never comes waits for good, and so
do the lane and every aggregate behind it. That happened on 2026-09-30: the
uart-wake lane's scalar control lost the SIGINT meant to end its
`continue`, and the maintainer's allcheck sat there until it was killed by
hand. The in-script interrupt now repeats (scripts/gdb_interrupt.py), but
only an outside bound covers a gdb that is stuck for any other reason.

So each `gdb-multiarch -q -batch` in scripts/run_kernel_*.sh must run under
`timeout`, on its own line or at the end of the line before it (a
continuation).

The bound must also be gdb's own. GitHub issue #1832: the alloc-rollback lane
bounded gdb with TIMEOUT_SECS, the budget its UART driver allows between two
bytes of output, so a loaded host that slowed the boot past 90 s killed a gdb
whose guest was still making progress. A `timeout "$TIMEOUT_SECS"` is refused;
use `${GDB_BATCH_TIMEOUT:-600}` as the other lanes do.

Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import sys

from pass_line import report_pass

SCRIPTS = pathlib.Path("scripts")
GDB = re.compile(r"gdb-multiarch(?: -\w+)* -batch")
NO_PROGRESS_BOUND = re.compile(r'timeout "?\$\{?TIMEOUT_SECS\b')


def main() -> int:
    runners = 0
    invocations = 0
    failures = []
    for path in sorted(SCRIPTS.glob("run_kernel_*.sh")):
        runners += 1
        lines = path.read_text().splitlines()
        for index, line in enumerate(lines):
            if not GDB.search(line) or line.lstrip().startswith("#"):
                continue
            invocations += 1
            previous = lines[index - 1] if index > 0 else ""
            continued = previous.rstrip().endswith("\\")
            command = previous + line if continued else line
            where = f"{path}:{index + 1}"
            if NO_PROGRESS_BOUND.search(command):
                failures.append(f"{where} bounds gdb with TIMEOUT_SECS, the "
                                "lane's budget for a silent guest; a slow "
                                "guest is then killed mid-boot (#1832). Use "
                                "${GDB_BATCH_TIMEOUT:-600}")
            elif "timeout" not in command:
                failures.append(f"{where} starts gdb with no outside "
                                "bound; a `continue` that never stops would "
                                "hold the lane and every aggregate behind "
                                "it. Run it under `timeout`")
    if failures:
        for failure in failures:
            print(f"ERROR\tgdb-bounded: {failure}")
        print(f"FAIL gdb-bounded: {len(failures)} badly bounded gdb invocation(s)")
        return 1
    report_pass("gdb-bounded",
                "every gdb a lane runner starts runs under a timeout of its own",
                gdb_invocations=invocations)
    return 0


if __name__ == "__main__":
    sys.exit(main())
