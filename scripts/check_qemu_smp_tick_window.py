#!/usr/bin/env python3
"""A multi-vCPU QEMU runner says how guest-tick bounds survive host load.

GitHub issue #1876 (the class of #1855, #1858 and #1870): under MTTCG the
guest timebase follows the host clock, so a guest wait of N ticks is a
wall-clock bound, and a verdict that depends on it fails under host load.
#1870's fix gave the riscv32 runner `-icount shift=0,sleep=off`, where guest
time counts instructions and no host load can stretch it.

So every scripts/run_* runner that puts `-smp` on a QEMU command line either
passes `-icount` in code, or carries a comment

    # qemu-tick-window: <kind> <reason>

naming one of KINDS and why that kind holds:

  progress       its guest-tick-bounded stages run under gdb and are driven
                 by scripts/gdb_progress.py, each declaring its span
                 (check_gdb_wallclock_continue.py, gdb-stage-span);
  parallel       it needs real host parallelism (race windows, stress, load),
                 so -icount, which runs the vCPUs round robin on one thread,
                 would change what it tests;
  host-ceiling   no guest-tick count decides its verdict: it waits for UART
                 lines or breakpoints under a host-time ceiling only.

Limits (lexical): a runner that builds `-smp` from a helper module is not
seen, and the reason text is reviewed, not verified.

Controls: scripts/check_qemu_smp_tick_window_controls.py.
Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import sys

from pass_line import report_pass

SCRIPTS = pathlib.Path("scripts")
MARKER = "qemu-tick-window:"
KINDS = ("progress", "parallel", "host-ceiling")
SMP = re.compile(r"""(^|[\s'"(\[,])-smp([\s'"\],]|$)""")
ICOUNT = re.compile(r"""(^|[\s'"(\[,])-icount([\s'"\],]|$)""")


def code_lines(text):
    return [line for line in text.splitlines()
            if not line.lstrip().startswith("#")]


def declared(text):
    """(kind, reason) of the file's tick-window comment, or None."""
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("#") and MARKER in stripped:
            words = stripped.split(MARKER, 1)[1].split(None, 1)
            if len(words) == 2 and words[0] in KINDS and words[1].strip():
                return words[0], words[1].strip()
            return ("bad", stripped)
    return None


def main() -> int:
    failures = []
    counts = {"icount": 0, **{kind: 0 for kind in KINDS}}
    scanned = 0
    for path in sorted(SCRIPTS.glob("run_*")):
        if path.suffix not in (".sh", ".py"):
            continue
        text = path.read_text(encoding="utf-8")
        code = code_lines(text)
        if not any(SMP.search(line) for line in code):
            continue
        scanned += 1
        if any(ICOUNT.search(line) for line in code):
            counts["icount"] += 1
            continue
        found = declared(text)
        if found is None:
            failures.append(f"{path}: -smp without -icount or a "
                            f"`# {MARKER} <kind> <reason>` comment")
        elif found[0] == "bad":
            failures.append(f"{path}: `{found[1]}` needs a kind among "
                            f"{', '.join(KINDS)} and a reason")
        else:
            counts[found[0]] += 1
    if scanned == 0:
        failures.append("no multi-vCPU runner found; the scan is broken")
    if failures:
        for line in failures:
            print(f"ERROR\tqemu-smp-tick-window: {line}. Under MTTCG a guest "
                  "tick bound is a host-time bound (#1855, #1870, #1876)")
        print(f"FAIL qemu-smp-tick-window: {len(failures)} runner(s)")
        return 1
    report_pass("qemu-smp-tick-window",
                f"{counts['icount']} -icount, " + ", ".join(
                    f"{counts[kind]} {kind}" for kind in KINDS) +
                " multi-vCPU runner(s)", files=scanned)
    return 0


if __name__ == "__main__":
    sys.exit(main())
