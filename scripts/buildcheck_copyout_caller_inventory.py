#!/usr/bin/env python3
"""The contract's copyout caller sentences against both compiled graphs.

GitHub issue #1543. docs/MEMORY_SAFETY_CONTRACT.md names the direct callers
of `copy_to_user` and `copy_to_user_span` in two sentences of the form
"`<entry>` is reached from `a`, `b` and the `x` arm of `c`." The prose
drifted once: it named the outer `tcp_retained_rx_read` after the call moved
into `tcp_retained_rx_copy_span` (since #1841 the driver's
`net_rx_retained_copy_span`). This check reads those two sentences
(backticked names; a name followed by "arm of" is a branch label, not a
function) and compares each set with the direct function-level callers in
the QEMU and RPi5 callgraph.tsv tables. It parses no Takibi source.

It also checks the scalar-writer sentence "The normal QEMU and RPi5 call
graphs agree on N direct edges into `w1`, ... and `wk`, with no
function-value references to these entries": both graphs must hold the
same set of N deduplicated (caller, writer) edges and no value reference
to any named writer (#203). The window sentences "agree on all N direct
`user_access_window_open` and `user_access_window_close` callers, with no
function-value references to either entry. M callers read userspace. The
K writers are `w1`, ... and `wk`." must match too: each graph gives both
entries the same N callers, the named writers are K of them, the other M
are the readers, and no value reference exists. A named writer must be a
copy-out entry or a named scalar writer, and no such writer may be left
among the readers (#203).

Boundary: function names and direct edges only. Branches within a function,
the dated physical call-site tally, provenance, aliasing and initialization
are outside it. The tally sentence must keep its date and commit.

Controls: a stale outer name in the prose, a direct edge moved to the outer
function, a dropped caller, a changed tally date, an added scalar-writer
edge, a function-value reference to a writer, a target-only edge and a
changed edge count must each fail, as must a new window caller, a window
caller on one entry only, a window value reference, a dropped named writer
and a changed reader count.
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
SCALAR = re.compile(r"call graphs agree on (\d+) direct edges into\s+(.*?),"
                    r"\s+with no\s+function-value references to these "
                    r"entries\.", re.S)
WINDOW = re.compile(r"agree on all (\w+) direct\s+`user_access_window_open` "
                    r"and `user_access_window_close` callers, with\s+no "
                    r"function-value references to either entry\.\s+"
                    r"(\w+) callers read userspace\.\s+The (\w+) writers "
                    r"are (.*?)\. ", re.S)
WINDOW_ENTRIES = ("user_access_window_open", "user_access_window_close")
WORDS = {w: i for i, w in enumerate(
    "zero one two three four five six seven eight nine ten eleven "
    "twelve".split())}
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


def scalar_writers(text):
    match = SCALAR.search(text)
    if not match:
        raise ValueError(f"{DOC}: no scalar-writer edge sentence")
    return int(match.group(1)), set(re.findall(r"`(\w+)`", match.group(2)))


def scalar_problems(text, tables):
    try:
        count, writers = scalar_writers(text)
    except ValueError as error:
        return [str(error)]
    errors, edges = [], {}
    for label, rows in tables.items():
        edges[label] = {(row["name"], callee_name(e)) for row in rows
                        for e in row["callees"] if callee_name(e) in writers}
        for row in rows:
            for e in row["values"]:
                if callee_name(e) in writers:
                    errors.append(f"{label}: {row['name']} takes the value "
                                  f"of scalar writer {callee_name(e)}")
        if len(edges[label]) != count:
            errors.append(f"{label}: {len(edges[label])} direct scalar-writer "
                          f"edges; {DOC} states {count}")
    first, *rest = edges.values()
    for other in rest:
        for caller, writer in sorted(first ^ other):
            errors.append(f"targets disagree on edge {caller} -> {writer}")
    return errors


def window_problems(text, tables):
    match = WINDOW.search(text)
    if not match:
        return [f"{DOC}: no user access window caller sentences"]
    total, readers, count = (WORDS.get(match.group(i).lower(), -1)
                             for i in (1, 2, 3))
    writers = set(re.findall(r"`(\w+)`", match.group(4)))
    errors = []
    if len(writers) != count or readers + count != total:
        errors.append(f"{DOC}: window counts {total}, {readers} readers and "
                      f"{count} writers ({len(writers)} named) disagree")
    try:
        known = set(ENTRIES) | scalar_writers(text)[1]
    except ValueError as error:
        return errors + [str(error)]
    for name in sorted(writers - known):
        errors.append(f"{DOC}: window writer {name} is neither a copy-out "
                      f"entry nor a named scalar writer")
    for label, rows in tables.items():
        sets = [compiled_callees(rows, e) for e in WINDOW_ENTRIES]
        for name in sorted((sets[0] - writers) & known):
            errors.append(f"{label}: writer {name} opens the window but is "
                          f"not among {DOC}'s window writers")
        if sets[0] != sets[1]:
            errors.append(f"{label}: window open and close callers differ: "
                          f"{sorted(sets[0] ^ sets[1])}")
        for entry, have in zip(WINDOW_ENTRIES, sets):
            if len(have) != total:
                errors.append(f"{label}: {len(have)} direct callers of "
                              f"{entry}; {DOC} states {total}")
            for name in sorted(writers - have):
                errors.append(f"{label}: named writer {name} does not call "
                              f"{entry}")
        for row in rows:
            for e in row["values"]:
                if callee_name(e) in WINDOW_ENTRIES:
                    errors.append(f"{label}: {row['name']} takes the value "
                                  f"of {callee_name(e)}")
    return errors


def compiled_callees(rows, entry):
    return {row["name"] for row in rows
            if entry in [callee_name(e) for e in row["callees"]]}


def problems(text, tables):
    errors = scalar_problems(text, tables) + window_problems(text, tables)
    try:
        docs = documented(text)
    except ValueError as error:
        return errors + [str(error)]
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
        if row["name"] == "net_rx_retained_copy_span":
            row["callees"] = [e for e in row["callees"]
                              if callee_name(e) != "copy_to_user_span"]
        if row["name"] == "net_rx_copy_to_user":
            row["callees"] = row["callees"] + ["copy_to_user_span@-"]
        out.append(row)
    return out


def dropped(rows):
    return [dict(row, callees=[e for e in row["callees"]
                               if callee_name(e) != "copy_to_user"])
            if row["name"] == "syscall_uname_with" else row for row in rows]


def scalar_edge(rows, field="callees"):
    return [dict(row, **{field: row[field] + ["user_write_u64@-"]})
            if row["name"] == "syscall_uname_with" else row for row in rows]


def window_edge(rows, entries=WINDOW_ENTRIES, field="callees"):
    return [dict(row, **{field: row[field] + [f"{e}@-" for e in entries]})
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
    stale = text.replace("`net_rx_retained_copy_span`, `tcp_rx_copy`",
                         "`net_rx_copy_to_user`, `tcp_rx_copy`")
    controls = {
        "stale outer caller name": (stale, tables),
        "direct edge moved to the outer function":
            (text, {k: moved_edge(v) for k, v in tables.items()}),
        "dropped caller": (text, {k: dropped(v) for k, v in tables.items()}),
        "changed tally date": (text.replace("2026-12-03 audit",
                                            "2026-12-04 audit"), tables),
        "added scalar-writer edge":
            (text, {k: scalar_edge(v) for k, v in tables.items()}),
        "function-value reference to a scalar writer":
            (text, {k: scalar_edge(v, "values") for k, v in tables.items()}),
        "edge on one target only":
            (text, dict(tables, rpi5=scalar_edge(tables["rpi5"]))),
        "changed scalar edge count":
            # Derived from the stated count, so the control survives a
            # change to it (#1563 moved it from 39).
            (re.sub(r"agree on (\d+) direct",
                    lambda m: "agree on %d direct" % (int(m.group(1)) - 1),
                    text, count=1), tables),
        "new window caller":
            (text, {k: window_edge(v) for k, v in tables.items()}),
        "window caller on one entry only":
            (text, {k: window_edge(v, WINDOW_ENTRIES[:1])
                    for k, v in tables.items()}),
        "window value reference":
            (text, {k: window_edge(v, field="values")
                    for k, v in tables.items()}),
        "dropped named window writer":
            (text.replace("`user_write_u64` and `user_zero_fill`. The "
                          "compiler", "`user_zero_fill`. The compiler"),
             tables),
        "reader named as a window writer":
            (text.replace("The five writers are `copy_to_user`,",
                          "The five writers are `copy_from_user`,"), tables),
        "changed window reader count":
            (text.replace("Four callers read", "Three callers read"), tables),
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
    edges, _ = scalar_writers(text)
    report_pass("copyout-caller-inventory",
                f"{callers} documented direct callers, {edges} scalar-"
                f"writer edges and the window callers match both compiled "
                f"graphs; {len(controls)} "
                f"controls rejected",
                callers=callers, scalar_edges=edges, controls=len(controls))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
