#!/usr/bin/env python3
"""The contract's copyout caller sentences against both compiled graphs.

GitHub issue #1543. docs/MEMORY_SAFETY_CONTRACT.md names the direct callers
of `copy_to_user` and `copy_to_user_span` in two sentences of the form
"`<entry>` is reached from `a`, `b` and the `x` arm of `c`." The prose
drifted once: it named the outer `tcp_retained_rx_read` after the call moved
into `tcp_retained_rx_copy_span`. This check reads only those two sentences
(backticked names; a name followed by "arm of" is a branch label, not a
function) and compares each set with the direct function-level callers in
the QEMU and RPi5 callgraph.tsv tables. It parses no Takibi source.

Boundary: function names and direct edges only. Branches within a function,
the dated physical call-site tally, provenance, aliasing and initialization
are outside it. The tally sentence must keep its date and commit.

Controls: a stale outer name in the prose, a direct edge moved to the outer
function, and a dropped caller must each fail.
"""

import re
import sys
from pathlib import Path

from call_graph_table import TableError, callee_name, read
from pass_line import report_pass

DOC = Path("docs/MEMORY_SAFETY_CONTRACT.md")
ENTRIES = ("copy_to_user", "copy_to_user_span")
TALLY = ("The 2026-12-03 audit of the normal QEMU and RPi5 builds at "
         "`e80a396e0`\nmatched eight direct `copy_to_user_span` call sites.")
NAME = re.compile(r"`(\w+)`(\s+arm\s+of)?")


def documented(text):
    found = {}
    for entry in ENTRIES:
        match = re.search(rf"`{entry}` is reached from(.*?)\.(?:\s|$)",
                          text, re.S)
        if not match:
            raise ValueError(f"{DOC}: no sentence for `{entry}`")
        found[entry] = {m.group(1) for m in NAME.finditer(match.group(1))
                        if not m.group(2)}
    return found


def compiled(rows, entry):
    return {row["name"] for row in rows
            if entry in [callee_name(e) for e in row["callees"] + row["values"]]}


def problems(text, tables):
    errors = []
    try:
        docs = documented(text)
    except ValueError as error:
        return [str(error)]
    if TALLY not in text:
        errors.append(f"{DOC}: dated eight-site tally sentence changed")
    for label, rows in tables.items():
        for entry in ENTRIES:
            have = compiled(rows, entry)
            for name in sorted(docs[entry] - have):
                errors.append(f"{label}: {DOC} names {name} as a direct "
                              f"caller of {entry}; the graph does not")
            for name in sorted(have - docs[entry]):
                errors.append(f"{label}: {name} calls {entry} directly; "
                              f"{DOC} does not name it")
    return errors


def moved_edge(rows):
    out = []
    for row in rows:
        row = dict(row)
        if row["name"] == "tcp_retained_rx_copy_span":
            row["callees"] = [e for e in row["callees"]
                              if callee_name(e) != "copy_to_user_span"]
        if row["name"] == "tcp_retained_rx_read":
            row["callees"] = row["callees"] + ["copy_to_user_span@-"]
        out.append(row)
    return out


def dropped(rows):
    return [dict(row, callees=[e for e in row["callees"]
                               if callee_name(e) != "copy_to_user"])
            if row["name"] == "syscall_uname_with" else row for row in rows]


def main(argv):
    if len(argv) != 3:
        print("usage: buildcheck_copyout_caller_inventory.py QEMU.tsv RPI5.tsv",
              file=sys.stderr)
        return 2
    try:
        tables = {"qemu": read(argv[1]), "rpi5": read(argv[2])}
    except TableError as error:
        print(f"FAIL copyout-caller-inventory: {error}", file=sys.stderr)
        return 1
    text = DOC.read_text(encoding="ascii")
    errors = problems(text, tables)
    if errors:
        for error in errors:
            print(f"FAIL copyout-caller-inventory: {error}", file=sys.stderr)
        return 1
    stale = text.replace("`tcp_retained_rx_copy_span`, `tcp_rx_copy`",
                         "`tcp_retained_rx_read`, `tcp_rx_copy`")
    controls = {
        "stale outer caller name": (stale, tables),
        "direct edge moved to the outer function":
            (text, {k: moved_edge(v) for k, v in tables.items()}),
        "dropped caller": (text, {k: dropped(v) for k, v in tables.items()}),
        "changed tally date": (text.replace("2026-12-03 audit",
                                            "2026-12-04 audit"), tables),
    }
    failed = [label for label, (doc, graphs) in controls.items()
              if stale == text and label == "stale outer caller name"
              or not problems(doc, graphs)]
    if failed:
        for label in failed:
            print(f"FAIL copyout-caller-inventory: control not rejected: "
                  f"{label}", file=sys.stderr)
        return 1
    callers = sum(len(v) for v in documented(text).values())
    report_pass("copyout-caller-inventory",
                f"{callers} documented direct callers match both compiled "
                f"graphs; {len(controls)} controls rejected",
                callers=callers, controls=len(controls))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
