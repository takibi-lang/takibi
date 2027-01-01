#!/usr/bin/env python3
"""The use-closure ratchet (GitHub issue #1860, decision B stage 1).

A file may name only top-level items declared in itself or in a file of its
own transitive `use` closure. The compiler does not enforce that yet; it
writes every name that leaves the closure to `--facts useclosure.tsv`
(lib/use_closure.ml). This check reads that table from both kernels, the EL0
programs and the AMD64 boot image (#2785) and compares the union with
scripts/use_closure_inventory.tsv:

- `ref FILE NAME KIND DECLARED_IN`: a pinned reference. A reference in the
  facts that is not pinned fails (add the missing `use` instead); a pinned
  row the facts no longer show fails (delete it: the inventory only shrinks).
- `cycle FILE,FILE,...`: a set of files that `use` each other (one strongly
  connected component of the use graph). Mutual use is allowed in stage 1,
  but listed, so a new or vanished cycle is a visible diff here.

  buildcheck_use_closure.py TABLE...   (USE_CLOSURE_TABLES, Makefile)
  buildcheck_use_closure.py --write TABLE...    rewrite the inventory
  buildcheck_use_closure.py --control           planted missing use and stale row
  buildcheck_use_closure.py --control-amd64 TABLE...
                                                a missing use planted in the
                                                AMD64 boot image's table

`--inventory PATH` (first argument) names another inventory: the linux_user
programs and the riscv32 arch roots each have their own (stage 2, #1860).

--write is for removing rows after a fix and for the first recording; review
its diff: a new `ref` row is a missing `use`, not something to pin.
"""

from __future__ import annotations

import pathlib
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
INVENTORY = ROOT / "scripts" / "use_closure_inventory.tsv"
AMD64_BOOT = "kernel/arch/amd64/boot/"
USES_MARK = "# uses"
REFS_MARK = "# outside-closure"
HEADER = """\
# GitHub issue #1860 (decision B, 2026-12-19): names a kernel file uses from
# outside itself and its transitive `use` closure, and the cycles of the use
# graph. Written by scripts/buildcheck_use_closure.py --write from the
# compiles' --facts useclosure.tsv (see the Makefile rule). Shrink-only:
# fix a `ref` row by adding the `use` it lacks, then delete the row.
# ref<TAB>file<TAB>name<TAB>kind<TAB>declared_in | cycle<TAB>files
"""


def read_table(path):
    """(edges, refs) of one useclosure.tsv."""
    edges, refs, section = {}, set(), None
    for line in pathlib.Path(path).read_text().splitlines():
        if line in (USES_MARK, REFS_MARK):
            section = line
            continue
        cols = line.split("\t")
        if cols[0] == "file":
            continue
        if section == USES_MARK and len(cols) == 2:
            edges.setdefault(cols[0], set()).add(cols[1])
        elif section == REFS_MARK and len(cols) == 4:
            refs.add(("ref",) + tuple(cols))
        else:
            raise SystemExit(f"FAIL use-closure: {path}: malformed row {line!r}")
    if section != REFS_MARK:
        raise SystemExit(f"FAIL use-closure: {path}: no {REFS_MARK} section")
    return edges, refs


def cycles(edges):
    """Strongly connected components of more than one file, or a self-use."""
    index, low, stack, on, out = {}, {}, [], set(), set()
    nodes = set(edges) | {v for vs in edges.values() for v in vs}

    def visit(v):
        # Iterative Tarjan: the kernel's use chains are deep enough to
        # matter for Python's recursion limit only in a planted test, but
        # keep it safe.
        work = [(v, iter(sorted(edges.get(v, ()))))]
        index[v] = low[v] = len(index)
        stack.append(v)
        on.add(v)
        while work:
            node, it = work[-1]
            for w in it:
                if w not in index:
                    index[w] = low[w] = len(index)
                    stack.append(w)
                    on.add(w)
                    work.append((w, iter(sorted(edges.get(w, ())))))
                    break
                if w in on:
                    low[node] = min(low[node], index[w])
            else:
                work.pop()
                if work:
                    low[work[-1][0]] = min(low[work[-1][0]], low[node])
                if low[node] == index[node]:
                    comp = []
                    while True:
                        w = stack.pop()
                        on.discard(w)
                        comp.append(w)
                        if w == node:
                            break
                    if len(comp) > 1 or node in edges.get(node, ()):
                        out.add(("cycle", ",".join(sorted(comp))))

    for v in sorted(nodes):
        if v not in index:
            visit(v)
    return out


def observed(tables):
    rows = set()
    for t in tables:
        edges, refs = read_table(t)
        rows |= refs | cycles(edges)
    return rows


def read_inventory(path):
    rows = []
    for line in pathlib.Path(path).read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        rows.append(tuple(line.split("\t")))
    return rows


def compare(rows, pinned):
    problems = []
    seen = set()
    for r in pinned:
        if r in seen:
            problems.append(f"duplicate inventory row: {chr(9).join(r)}")
        seen.add(r)
    for r in sorted(rows - seen):
        if r[0] == "ref":
            problems.append(
                f"{r[1]} names {r[3]} {r[2]} from {r[4]}, which is outside its "
                f"`use` closure: add the `use` (not an inventory row)")
        else:
            problems.append(f"new use cycle {r[1]}: list it in the inventory "
                            f"or break it")
    for r in sorted(seen - rows):
        problems.append(f"stale inventory row (fixed? delete it): {chr(9).join(r)}")
    return problems


def write(rows, path):
    body = "".join("\t".join(r) + "\n" for r in sorted(rows))
    pathlib.Path(path).write_text(HEADER + body)


def control():
    import tempfile
    d = pathlib.Path(tempfile.mkdtemp(prefix="use-closure-control-"))
    table = d / "useclosure.tsv"
    table.write_text(
        "# uses\nfile\tuse\na.tkb\tb.tkb\nb.tkb\ta.tkb\n"
        "# outside-closure\nfile\tname\tkind\tdeclared_in\n"
        "a.tkb\tf\tfn\tc.tkb\n")
    inv = d / "inventory.tsv"
    write(observed([table]), inv)
    if compare(observed([table]), read_inventory(inv)):
        raise SystemExit("FAIL use-closure-control: a recorded table does not match itself")
    refused = 0
    # Planted missing use.
    planted = table.read_text() + "b.tkb\tg\tfn\tc.tkb\n"
    table.write_text(planted)
    if not any("outside its `use` closure" in p
               for p in compare(observed([table]), read_inventory(inv))):
        raise SystemExit("FAIL use-closure-control: a new outside-closure name passed")
    refused += 1
    # Stale row: the reference is fixed but its row stays.
    table.write_text(planted.replace("a.tkb\tf\tfn\tc.tkb\n", ""))
    write(observed([table]) | {("ref", "a.tkb", "f", "fn", "c.tkb")}, inv)
    if not any("stale" in p for p in compare(observed([table]), read_inventory(inv))):
        raise SystemExit("FAIL use-closure-control: a stale row passed")
    refused += 1
    # A new cycle.
    table.write_text(planted.replace("b.tkb\ta.tkb\n", "b.tkb\tc.tkb\nc.tkb\ta.tkb\n"))
    if not any("new use cycle" in p for p in compare(observed([table]), read_inventory(inv))):
        raise SystemExit("FAIL use-closure-control: a new cycle passed")
    refused += 1
    report_pass("use-closure-control",
                "a planted outside-closure name, a stale row and a new cycle are refused",
                refused=refused)


def control_amd64(tables):
    """A missing use planted in the AMD64 boot image's facts is refused.

    TABLES are the check's own inputs, so a build that no longer hands it the
    boot image's table fails here (GitHub issue #2785).
    """
    import tempfile
    boot = [t for t in tables
            if any(f.startswith(AMD64_BOOT) for f in read_table(t)[0])]
    if len(boot) != 1:
        raise SystemExit(f"FAIL use-closure-control-amd64: {len(boot)} tables of "
                         f"the AMD64 boot image among the inputs, not 1")
    name = "use_closure_planted_name"
    planted = pathlib.Path(tempfile.mkdtemp(prefix="use-closure-amd64-")) / "useclosure.tsv"
    planted.write_text(
        pathlib.Path(boot[0]).read_text() +
        f"{AMD64_BOOT}main.tkb\t{name}\tfn\t{AMD64_BOOT}fault.tkb\n")
    pinned = read_inventory(INVENTORY)
    before = set(compare(observed(tables), pinned))
    after = set(compare(observed([planted if t == boot[0] else t for t in tables]),
                        pinned))
    new = sorted(after - before)
    if not (len(new) == 1 and name in new[0] and "outside its `use` closure" in new[0]):
        raise SystemExit(f"FAIL use-closure-control-amd64: the planted name gave {new}")
    report_pass("use-closure-control-amd64",
                "a name planted outside the closure of the AMD64 boot image is refused",
                refused=len(new))


def main(argv):
    global INVENTORY
    if argv[:1] == ["--inventory"]:
        INVENTORY = (ROOT / argv[1]).resolve()
        argv = argv[2:]
    if argv == ["--control"]:
        control()
        return 0
    if argv[:1] == ["--control-amd64"] and argv[1:]:
        control_amd64(argv[1:])
        return 0
    do_write = argv[:1] == ["--write"]
    tables = argv[1:] if do_write else argv
    if not tables:
        print(__doc__, file=sys.stderr)
        return 2
    rows = observed(tables)
    if do_write:
        write(rows, INVENTORY)
        print(f"wrote {INVENTORY.relative_to(ROOT)}: {len(rows)} rows")
        return 0
    problems = compare(rows, read_inventory(INVENTORY))
    for p in problems:
        print(f"FAIL use-closure: {p}", file=sys.stderr)
    if problems:
        return 1
    refs = sum(1 for r in rows if r[0] == "ref")
    report_pass("use-closure",
                f"{refs} pinned outside-closure names and {len(rows) - refs} use "
                f"cycles match {INVENTORY.relative_to(ROOT)}",
                tables=len(tables), references=refs)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
