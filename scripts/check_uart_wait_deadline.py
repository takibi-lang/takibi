#!/usr/bin/env python3
"""Whole-boot UART waits renew on output (GitHub issue #1966, after #1958).

A boot read against a fixed wall-clock mark fails a guest that is still
writing when the host is loaded (D2858, D2863: the oops guest wrote its last
byte 0.25 s before a fixed 90 s deadline). scripts/uart_inactivity.py's
InactivityDeadline renews the budget on every arrival under a ceiling.

THE RULE. In scripts/*.py, a `while` (or `for`) loop bounded by a clock -- its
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

The scan covers `for` loops bounded from the body the same way (#1974). A
read hidden in a function or method of the same module counts as a read,
transitively, whatever the helper is named (#1974). A reassignment counts as
a renewal only when its value calls a clock or uses a name the loop itself
assigns: `deadline = start + 90` with a constant `start` is the same fixed
mark recomputed, not a renewal (#1974).

LIMITS. The scan is lexical within one module. A deadline renewed in a
called helper is refused (use the helper's object or a marker); a read
reached through an imported helper or a dynamic call is not seen.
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
CLOCK_CALL = re.compile(r"\b(?:%s)\s*\(" % "|".join(sorted(CLOCKS)))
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


def _direct_read(statements, helpers=frozenset()):
    for statement in statements:
        for node in ast.walk(statement):
            name = _call_name(node)
            if name is None:
                continue
            if name in READS and isinstance(node.func, ast.Attribute):
                return True
            if "uart" in name.lower() or name in helpers:
                return True
    return False


class _Calls(ast.NodeVisitor):
    """One pass over a module: each function's direct read and the names it
    calls, nested functions attributed to themselves."""

    def __init__(self):
        self.stack = []
        self.direct = set()
        self.calls = {}

    def _function(self, node):
        self.stack.append(node.name)
        self.calls.setdefault(node.name, set())
        self.generic_visit(node)
        self.stack.pop()

    visit_FunctionDef = visit_AsyncFunctionDef = _function

    def visit_Call(self, node):
        if self.stack:
            name = _call_name(node)
            if name is not None:
                owner = self.stack[-1]
                if (name in READS and isinstance(node.func, ast.Attribute)) \
                        or "uart" in name.lower():
                    self.direct.add(owner)
                self.calls[owner].add(name)
        self.generic_visit(node)


def _reading_helpers(tree):
    """Names of the module's functions that read, directly or through each
    other, whatever they are called (#1974)."""
    table = _Calls()
    table.visit(tree)
    helpers = set(table.direct)
    changed = True
    while changed:
        changed = False
        for name, called in table.calls.items():
            if name not in helpers and called & helpers:
                helpers.add(name)
                changed = True
    return frozenset(helpers)


def _reads(loop, helpers):
    """The body reads a stream, probes the UART by a helper named for it, or
    calls a same-module helper that reads."""
    return _direct_read(loop.body, helpers)


def _renewed(loop, deadlines):
    """Deadline names the body reassigns from a moving value: a clock call
    or a name the loop assigns. Recomputing a constant mark is no renewal."""
    loop_assigned = _assigned(loop.body)
    renewed = set()
    for statement in loop.body:
        for node in ast.walk(statement):
            if isinstance(node, ast.Assign):
                targets, value = node.targets, node.value
            elif isinstance(node, ast.AugAssign):
                targets, value = (node.target,), node.value
            elif isinstance(node, ast.AnnAssign) and node.value is not None:
                targets, value = (node.target,), node.value
            else:
                continue
            names = {n.id for t in targets for n in ast.walk(t)
                     if isinstance(n, ast.Name)}
            hit = names & deadlines
            if not hit:
                continue
            calls = {_call_name(n) for n in ast.walk(value)}
            used = {n.id for n in ast.walk(value) if isinstance(n, ast.Name)}
            if calls & CLOCKS or (used - names) & loop_assigned:
                renewed |= hit
    return renewed


def _bounds(loop):
    """(deadline names, asks InactivityDeadline) for a clock-bounded loop.

    Either the condition calls a clock, or the body names a clock reading
    (`now = time.monotonic()`) and an `if` compares it with something else."""
    test = getattr(loop, "test", None)
    calls = {_call_name(n) for n in ast.walk(test)} if test else set()
    if calls & CLOCKS:
        names = {n.id for n in ast.walk(test) if isinstance(n, ast.Name)}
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
    if not CLOCK_CALL.search(source):
        return ()  # every bound needs a clock call; skip the parse
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return ()
    lines = source.splitlines()
    helpers = None
    found = []
    for loop in ast.walk(tree):
        if not isinstance(loop, (ast.While, ast.For, ast.AsyncFor)):
            continue
        deadlines, inactivity = _bounds(loop)
        if not deadlines and not inactivity:
            continue
        if not _direct_read(loop.body):
            if helpers is None:
                helpers = _reading_helpers(tree)
            if not _reads(loop, helpers):
                continue
        if inactivity:
            verdict = "inactivity"
        elif _renewed(loop, deadlines):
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
