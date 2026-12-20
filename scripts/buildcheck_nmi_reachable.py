#!/usr/bin/env python3
"""Refuse an AtomicU64Cell writer or a masking lock reachable from an `nmi` root.

GitHub issue #1841 slice 6c and #1929 (maintainer decision (b), 2026-12-20).
A pseudo-NMI root (`!{nmi}`, #920) can arrive while its core is inside any
masking lock or in the middle of a cell store. On RV32 the AtomicU64Cell store
is a sequence lock: a writer interrupted by a root that stores the same cell
would spin forever. A masking lock taken in the root deadlocks the same way.

The check walks every call edge (callees and function values) from each
function whose effects include `nmi`, in each compiled call graph given, and
refuses any reachable function that:
  - is atomic_u64_cell_store, or
  - declares an acquires_lock_* effect, or is mutex_irq_save (the masking
    save every pool lock takes).
There is no allowlist: a statically reachable path is refused even when a
run-time condition makes it dead, because nothing checks that condition.

Usage: buildcheck_nmi_reachable.py CALLGRAPH.tsv [CALLGRAPH.tsv ...]
       buildcheck_nmi_reachable.py --self-test
"""
import collections
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pass_line import report_pass  # noqa: E402

CELL_WRITERS = {"atomic_u64_cell_store"}
MASKING_SAVES = {"mutex_irq_save"}


def load(path):
    rows = [l.rstrip("\n").split("\t") for l in open(path)
            if not l.startswith("#")]
    ix = {h: i for i, h in enumerate(rows[0])}
    graph = collections.defaultdict(set)
    effects = {}
    for r in rows[1:]:
        name = r[ix["name"]]
        effects[name] = set(r[ix["declared"]].split(",")) | \
            set(r[ix["effects"]].split(","))
        for col in ("callees", "values"):
            v = r[ix[col]]
            if v != "-":
                for c in v.split(","):
                    graph[name].add(c.split("@")[0])
    return graph, effects


def failures(path):
    graph, effects = load(path)
    roots = sorted(n for n, e in effects.items() if "nmi" in e)
    bad = []
    for root in roots:
        parent = {root: None}
        queue = [root]
        while queue:
            n = queue.pop(0)
            for c in sorted(graph[n]):
                if c not in parent:
                    parent[c] = n
                    queue.append(c)
        for n in sorted(parent):
            why = None
            if n in CELL_WRITERS:
                why = "AtomicU64Cell writer"
            elif n in MASKING_SAVES or any(
                    e.startswith("acquires_lock_") for e in effects.get(n, ())):
                why = "masking lock"
            if why:
                chain, m = [], n
                while m:
                    chain.append(m)
                    m = parent[m]
                bad.append("%s: nmi root %s reaches %s %s: %s" % (
                    path, root, why, n, " <- ".join(chain)))
    return bad, roots


HEADER = ("# takibi call graph\nfile\tline\tend_line\tname\tqualifiers\t"
          "declared\teffects\tparams\treturns\tcallees\tcallers\tvalues\t"
          "body_hash\n")


def row(name, effects="-", callees="-", values="-"):
    return "f\t1\t1\t%s\t-\t%s\t%s\t-\t-\t%s\t-\t%s\t-\n" % (
        name, effects, effects, callees, values)


def self_test():
    cases = [
        ("cell writer via call", [row("r", "nmi", "a@f:1"),
                                  row("a", callees="atomic_u64_cell_store@f:2"),
                                  row("atomic_u64_cell_store")], True),
        ("masking save", [row("r", "nmi", "mutex_irq_save@f:1"),
                          row("mutex_irq_save")], True),
        ("lock effect via value", [row("r", "nmi", values="l@f:1"),
                                   row("l", "acquires_lock_40_x")], True),
        ("clean root", [row("r", "nmi", "a@f:1"), row("a"),
                        row("other", callees="atomic_u64_cell_store@f:1"),
                        row("atomic_u64_cell_store")], False),
    ]
    with tempfile.TemporaryDirectory(prefix="nmi-reach-") as tmp:
        for name, rows, want in cases:
            p = os.path.join(tmp, "g.tsv")
            with open(p, "w") as f:
                f.write(HEADER + "".join(rows))
            got = bool(failures(p)[0])
            if got != want:
                print("FAIL nmi-reachable-control: %s: refused=%s" % (name, got),
                      file=sys.stderr)
                return 1
    report_pass("nmi-reachable-control", "a cell writer, a masking save and a "
                "lock effect reachable from an nmi root are refused; a clean "
                "root passes", controls=len(cases))
    return 0


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    if self_test():
        return 1
    bad, roots = [], set()
    for path in argv:
        b, r = failures(path)
        bad += b
        roots |= set(r)
    for line in bad:
        print("FAIL nmi-reachable: " + line, file=sys.stderr)
    if bad:
        return 1
    if not roots:
        print("FAIL nmi-reachable: no nmi root found; the check would be vacuous",
              file=sys.stderr)
        return 1
    report_pass("nmi-reachable", "%d nmi root(s) (%s) reach no AtomicU64Cell "
                "writer and no masking lock in %d call graph(s)"
                % (len(roots), ", ".join(sorted(roots)), len(argv)),
                roots=len(roots), graphs=len(argv))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
