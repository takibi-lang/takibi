#!/usr/bin/env python3
"""What may be held across an in-place sleep (GitHub issue #1586, D40).

Since #1586 a task sleeps in place for a TaskMutex, the ext2 reader drain
or a full scratch pool, at any depth of a syscall, so the lock guards live
in its callers stay held while it is off the CPU. The compiler already
refuses a sleep under a SpinLock, a masking Mutex, preempt_off or an
interrupt root. This check adds the reviewed list of what remains: every
guard type that the compiler's held-guard facts (heldguards.tsv) show held
or maybe-held (on some paths, or inside a variant not matched yet, #1776)
at a call that reaches kernel_process_sleep_in_place must be listed in
ALLOWED with the reason a sleeper may hold it. A new guard type held across
a sleep is a review, not a silent change, and an entry no kernel needs any
more is refused so the list stays the current set.

Usage: buildcheck_sleep_held_guards.py <main.o.facts dir>...
"""

import csv
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import call_graph_table  # noqa: E402
from pass_line import report_pass  # noqa: E402

SLEEP = "kernel_process_sleep_in_place"

# guard type -> why a sleeper may hold it. Each is a non-masking lock
# (rank below 40) whose holder may itself sleep, as Linux's mutexes may be
# held across schedule(); the rank order keeps the wait-for graph acyclic.
ALLOWED = {
    "Ext2MutationGuard": "rank 20, outermost filesystem lock; held across "
        "block I/O and pipe or TCP waits below it",
    "Ext2DrainGuard": "rank 20, the mutation lock before its reader drain; "
        "the drain sleep itself is the wait",
    "Ext2InodeGuard": "rank 19, per-inode TaskMutex held across block I/O",
    "Ext2PositionGuard": "rank 18, file-position TaskMutex held across "
        "the read or write it orders",
    "TcpConnectionOwner": "rank 30, the connection TaskMutex; a descriptor "
        "close or transmit may wait for the device or a pipe below it",
    "EpollOwner": "rank 28, an epoll instance's TaskMutex; epoll_ctl, a look "
        "and the close take a pipe's or a connection's lock below it",
    "PipeOwner": "rank 30, a pipe's TaskMutex, whose waiters sleep; splice to "
        "a file holds it across the write, so the bytes leave the pipe once "
        "the file has them",
    "InitOnceGuard": "rank 30, the first init_once (net_init); its holders "
        "run at boot with no task, so their waits spin",
}


def sleepers(rows):
    callers = {}
    for row in rows:
        for entry in row["callees"]:
            callers.setdefault(call_graph_table.callee_name(entry), set()).add(
                row["name"])
    reach = {SLEEP}
    todo = [SLEEP]
    while todo:
        name = todo.pop()
        for caller in callers.get(name, ()):
            if caller not in reach:
                reach.add(caller)
                todo.append(caller)
    return reach


def problems(held_rows, reach, allowed):
    found = {}
    for row in held_rows:
        if row.get("state") not in ("held", "maybe-held") or not row.get("guard_type"):
            continue
        if row["callee"] in reach:
            found.setdefault(row["guard_type"], (row["caller"], row["callee"]))
    return {g: site for g, site in found.items() if g not in allowed}, found


def read_held(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f, delimiter="\t"))


def controls():
    reach = {SLEEP, "lock_take"}
    rows = [{"state": "held", "guard_type": "PlantedGuard", "caller": "f",
             "callee": "lock_take"},
            {"state": "held", "guard_type": "TcpConnectionOwner", "caller": "g",
             "callee": "lock_take"},
            {"state": "held", "guard_type": "OtherGuard", "caller": "h",
             "callee": "no_sleep"},
            {"state": "maybe-held", "guard_type": "VariantGuard",
             "caller": "k", "callee": "lock_take"},
            {"state": "none", "guard_type": "", "caller": "m",
             "callee": "lock_take"}]
    bad, _ = problems(rows, reach, ALLOWED)
    if set(bad) != {"PlantedGuard", "VariantGuard"}:
        print("ERROR sleep-held-guards: control judged wrongly:", sorted(bad))
        sys.exit(1)


def main():
    controls()
    seen = set()
    for facts in sys.argv[1:]:
        d = Path(facts)
        rows = call_graph_table.read(d / "callgraph.tsv")
        names = {r["name"] for r in rows}
        if SLEEP not in names:
            print(f"ERROR sleep-held-guards: {d}: {SLEEP} is not in the call "
                  "graph; update this check with the sleep primitive")
            sys.exit(1)
        bad, found = problems(read_held(d / "heldguards.tsv"),
                              sleepers(rows), ALLOWED)
        for guard, (caller, callee) in sorted(bad.items()):
            print(f"ERROR sleep-held-guards: {d}: {caller} holds {guard} at a "
                  f"call of {callee}, which reaches {SLEEP}; review it and "
                  "add it to ALLOWED with the reason, or release it first")
        if bad:
            sys.exit(1)
        seen |= set(found)
    stale = set(ALLOWED) - seen
    if stale:
        print("ERROR sleep-held-guards: ALLOWED lists guard types no kernel "
              f"holds across a sleep any more: {sorted(stale)}; remove them")
        sys.exit(1)
    report_pass("sleep-held-guards",
                f"{len(seen)} guard type(s) held across an in-place sleep, "
                "each reviewed; a planted one is refused, held or in a variant",
                guard_types=len(seen), tables=len(sys.argv) - 1)


if __name__ == "__main__":
    main()
