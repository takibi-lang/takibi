#!/usr/bin/env python3
"""The entry that a non-maskable interrupt takes calls only `nmi` functions.

Usage: buildcheck_nmi_entry.py <kernel>.facts/callgraph.tsv...

GitHub issue #2560. The debug stop of another CPU arrives as an interrupt
above the priority mask, so it can interrupt the holder of any lock
(kernel/arch/arm64/kernel/gicv2.tkb). The compiler holds a function that
declares `nmi` to taking no lock and to leaving the interrupt mask alone, but
no function type says `nmi`, so it accepts any function at the place that
serves the stop. This check closes that place on the compiler's own call graph
(scripts/call_graph_table.py):

- every function that gic_irq_dispatch calls declares `nmi`, but for the three
  that run only after the debug stop has been served and has returned;
- what the steps around it call (they make the frame and give it back) has no
  effect that an `nmi` function may not reach;
- none of them calls through a function value or names one.

Trusted: that the three run only for an ordinary interrupt, which is the order
of the statements in gic_irq_dispatch, and that GIC_DEBUG_STOP_SGI is the one
source above the mask. The hooks of the exception entry are not looked at.

Exit code only (0 = pass, 1 = fail).
"""

import sys

import call_graph_table
from pass_line import report_pass

FILE = "kernel/arch/arm64/kernel/gicv2.tkb"
DISPATCH = "gic_irq_dispatch"
AROUND = ("platform_irq_dispatch", "platform_el0_irq_dispatch",
          "gic_irq_dispatch_leveled")
ORDINARY = ("irq_nest_open", "gic_irq_dispatch_after_open", "irq_nest_close")
# What the compiler refuses in the reach of `nmi` (EFFECTS.md) and the table
# shows as an inferred effect.
FORBIDDEN = {"locks", "may_block", "no_handler_lock", "allocates", "logs",
             "requires_irq_unmasked"}


def problems_of(rows: list[dict]) -> tuple[list[str], int]:
    """Problems, and the `nmi` functions that the dispatch calls."""
    problems, served = [], 0
    by_entry = {f"{row['name']}@{row['file']}:{row['line']}": row for row in rows}
    path = {}
    for name in (DISPATCH, *AROUND):
        found = [row for row in rows if row["name"] == name and row["file"] == FILE]
        if len(found) != 1:
            return [f"{name} is not defined once in {FILE}; a rename would leave "
                    "this check matching nothing"], 0
        path[name] = found[0]
    for name, row in path.items():
        for value in row["values"]:
            problems.append(f"{name} names {value} as a value, so this table does "
                            "not say who calls it")
        for entry in row["callees"]:
            callee = call_graph_table.callee_name(entry)
            if name != DISPATCH and callee in path:
                continue
            if name == DISPATCH and callee in ORDINARY:
                continue
            target = by_entry.get(entry)
            if target is None:
                problems.append(f"{name} calls {entry}, which has no definition "
                                "here to look at")
            elif name == DISPATCH:
                if "nmi" in target["declared"].split(","):
                    served += 1
                else:
                    problems.append(
                        f"{target['file']}:{target['line']} {callee}: {name} calls it "
                        "where a non-maskable interrupt may have been taken, and it "
                        "does not declare nmi")
            elif bad := sorted(FORBIDDEN & set(target["effects"])):
                problems.append(
                    f"{target['file']}:{target['line']} {callee}: {name} calls it on "
                    f"the way of a non-maskable interrupt, and it has {', '.join(bad)}")
    called = {call_graph_table.callee_name(e) for e in path[DISPATCH]["callees"]}
    for name in ORDINARY:
        if name not in called:
            problems.append(f"{DISPATCH} no longer calls {name}; take it off the list")
    if not served:
        problems.append(f"{DISPATCH} calls no nmi function, so nothing serves the stop")
    return problems, served


def planted(rows: list[dict], name: str, column: str, change) -> list[dict]:
    copy = [dict(row) for row in rows]
    matches = [row for row in copy if row["name"] == name]
    if len(matches) != 1:
        raise SystemExit(f"FAIL nmi-entry: the control's subject {name} is in the "
                         f"table {len(matches)} times, not once")
    matches[0][column] = change(matches[0][column])
    return copy


def controls(rows: list[dict]) -> dict[str, tuple[list[dict], str]]:
    """Defects planted in the real table, and what must refuse each."""
    handler = "kernel_world_stop_serve"
    locked = next(f"{row['name']}@{row['file']}:{row['line']}" for row in rows
                  if "locks" in row["effects"] and "nmi" not in row["declared"])
    return {
        "a handler that says interrupt":
            (planted(rows, handler, "declared", lambda d: d.replace("nmi", "interrupt")),
             "does not declare nmi"),
        "a handler that says nothing":
            (planted(rows, handler, "declared", lambda _: "-"), "does not declare nmi"),
        "one more function in the dispatch":
            (planted(rows, DISPATCH, "callees", lambda c: c + [locked]),
             "does not declare nmi"),
        "a call through a function value":
            (planted(rows, DISPATCH, "callees", lambda c: c + ["*"]), "no definition"),
        "a function named as a value":
            (planted(rows, DISPATCH, "values", lambda c: c + [locked]), "as a value"),
        "a lock on the way to the dispatch":
            (planted(rows, AROUND[0], "callees", lambda c: c + [locked]),
             "on the way of a non-maskable interrupt"),
        "a dispatch under another name":
            (planted(rows, DISPATCH, "name", lambda _: "gic_dispatch"), "not defined once"),
        "an ordinary step that is gone":
            (planted(rows, DISPATCH, "callees", lambda c: [
                e for e in c if not e.startswith(ORDINARY[0] + "@")]), "take it off"),
    }


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__.splitlines()[2], file=sys.stderr)
        return 2
    served = count = 0
    for path in sys.argv[1:]:
        try:
            rows = call_graph_table.read(path)
        except (OSError, call_graph_table.TableError) as error:
            print(f"FAIL nmi-entry: {error}")
            return 1
        problems, served = problems_of(rows)
        if problems:
            for problem in problems:
                print(f"ERROR nmi-entry: {problem}")
            print(f"FAIL nmi-entry: {path}: a non-maskable interrupt reaches a function "
                  "that the compiler does not hold to nmi (#2560)")
            return 1
        cases = controls(rows)
        count += len(cases)
        for name, (table, message) in cases.items():
            if not any(message in problem for problem in problems_of(table)[0]):
                print(f"FAIL nmi-entry: control '{name}' was not refused, so this check "
                      "proves nothing")
                return 1
    report_pass("nmi-entry", f"{DISPATCH} calls {served} nmi functions and three that run "
                f"after the debug stop, in {len(sys.argv) - 1} kernels; {count} controls "
                "rejected", served=served, controls=count)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
