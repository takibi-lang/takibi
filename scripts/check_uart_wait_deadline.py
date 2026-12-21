#!/usr/bin/env python3
"""Whole-boot UART waits renew on output (GitHub issue #1966, after #1958).

A boot read against a fixed wall-clock mark fails a guest that is still
writing when the host is loaded (D2858, D2863: the oops guest wrote its last
byte 0.25 s before a fixed 90 s deadline). scripts/uart_inactivity.py's
InactivityDeadline renews the budget on every arrival under a ceiling.

THE RULE. In scripts/*.py, a `while` loop bounded by a clock -- its
condition calls time.monotonic/time/perf_counter/an injected clock, or its
body reads one into a name and an `if` compares that name -- and whose body
reads (recv, read, readline, read_until, recv_into, select, expect, or a
helper whose name says uart), is accepted only when one of these holds:

- the condition asks an inactivity helper (`.expired(...)`/`.remaining(...)`:
  InactivityDeadline, or the PTY smoke test's ProgressTimeout);
- the body reassigns a deadline named in the condition: the driver renews on
  progress itself (run_kernel_uart_driver.py, run_kernel_ddb_driver.py,
  kernel_net_test.py, #620/#1554);
- the `while` line, or the line just above it, carries
  `# fixed-deadline: <reason>` with a reason of at least three words. That
  marks a reviewed wait that is not a whole-boot UART read: an exit wait, a
  drain, a network silence window, a board session not slowed by host load.

LIMITS. The scan is lexical over one loop. A deadline renewed in a called
helper is refused (use the helper's object or a marker); a body that merely
recomputes a constant deadline reads as a renewal; a `for` loop, or a read
hidden in a helper not named for the UART, is not seen.
"""

import ast
import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import per_file

ROOT = Path(__file__).resolve().parent.parent
CLOCKS = {"monotonic", "time", "perf_counter", "clock"}
READS = {"recv", "read", "readline", "read_until", "recv_into", "select",
         "expect"}
INACTIVITY = {"expired", "remaining"}
MARKER = re.compile(r"#\s*fixed-deadline:\s*(.*)$")


def _call_name(node):
    if not isinstance(node, ast.Call):
        return None
    if isinstance(node.func, ast.Attribute):
        return node.func.attr
    if isinstance(node.func, ast.Name):
        return node.func.id
    return None


def _assigned(statements):
    names = set()
    for statement in statements:
        for node in ast.walk(statement):
            targets = ()
            if isinstance(node, ast.Assign):
                targets = node.targets
            elif isinstance(node, (ast.AugAssign, ast.AnnAssign)):
                targets = (node.target,)
            for target in targets:
                names |= {n.id for n in ast.walk(target) if isinstance(n, ast.Name)}
    return names


def _marked(lines, lineno):
    for index in (lineno - 1, lineno - 2):
        if 0 <= index < len(lines):
            match = MARKER.search(lines[index])
            if match and len(match.group(1).split()) >= 3:
                return True
    return False


def _reads(loop):
    """The body reads a stream, or probes the UART by a helper named for it."""
    for statement in loop.body:
        for node in ast.walk(statement):
            name = _call_name(node)
            if name is None:
                continue
            if name in READS and isinstance(node.func, ast.Attribute):
                return True
            if "uart" in name.lower():
                return True
    return False


def _bounds(loop):
    """(deadline names, asks InactivityDeadline) for a clock-bounded loop.

    Either the condition calls a clock, or the body names a clock reading
    (`now = time.monotonic()`) and an `if` compares it with something else."""
    calls = {_call_name(n) for n in ast.walk(loop.test)}
    if calls & CLOCKS:
        names = {n.id for n in ast.walk(loop.test) if isinstance(n, ast.Name)}
        return names, bool(calls & INACTIVITY)
    clock_names = set()
    for statement in loop.body:
        for node in ast.walk(statement):
            if isinstance(node, ast.Assign) and _call_name(node.value) in CLOCKS:
                clock_names |= {t.id for t in node.targets if isinstance(t, ast.Name)}
    names = set()
    inactivity = False
    for statement in loop.body:
        for node in ast.walk(statement):
            if not isinstance(node, (ast.If, ast.While)):
                continue
            compared = [n for n in ast.walk(node.test) if isinstance(n, ast.Compare)]
            for compare in compared:
                used = {n.id for n in ast.walk(compare) if isinstance(n, ast.Name)}
                inner = {_call_name(n) for n in ast.walk(compare)}
                if used & clock_names or inner & CLOCKS:
                    names |= used - clock_names
            inner = {_call_name(n) for n in ast.walk(node.test)}
            if inner & INACTIVITY and (inner & CLOCKS or any(
                    isinstance(n, ast.Name) and n.id in clock_names
                    for n in ast.walk(node.test))):
                inactivity = True
    return names, inactivity


@per_file
def verdicts_in(source):
    """(line, verdict) for each clock-bounded read loop in one module's source.

    verdict is "inactivity", "renews", "marked" or "fixed"."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return ()
    lines = source.splitlines()
    found = []
    for loop in ast.walk(tree):
        if not isinstance(loop, ast.While) or not _reads(loop):
            continue
        deadlines, inactivity = _bounds(loop)
        if not deadlines and not inactivity:
            continue
        if inactivity:
            verdict = "inactivity"
        elif deadlines & _assigned(loop.body):
            verdict = "renews"
        elif _marked(lines, loop.lineno):
            verdict = "marked"
        else:
            verdict = "fixed"
        found.append((loop.lineno, verdict))
    return tuple(sorted(found))


def problems_in(source, name):
    """Each fixed-deadline read loop in one module's source, as a message."""
    return tuple(
        f"{name}:{line}: read loop under a fixed wall-clock deadline; "
        "use uart_inactivity.InactivityDeadline, renew the deadline on "
        "output, or mark a reviewed non-boot wait with "
        "'# fixed-deadline: <reason>' (#1966)"
        for line, verdict in verdicts_in(source) if verdict == "fixed")


def problems(source):
    return problems_in(source, "<source>")


def main():
    found = []
    scripts = sorted((ROOT / "scripts").glob("*.py"))
    for path in scripts:
        found += problems_in(path.read_text(), path.name)
    if found:
        print("\n".join(found), file=sys.stderr)
        return 1
    report_pass("uart-wait-deadline",
                "every read loop under a clock renews, uses InactivityDeadline, or is marked",
                scripts=len(scripts))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
