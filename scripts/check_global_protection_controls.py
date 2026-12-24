#!/usr/bin/env python3
"""Negative controls for buildcheck_global_protection.py (GitHub issue #1012).

The ratchet itself runs in kernelbuild on the compiler's tables; these
controls feed it synthetic tables, so they need no build: an unlisted
unprotected global, a stale row (migrated or deleted), a duplicate row, a
row with no reader, a scratch global, a test or model file, an empty table,
another format and an unknown class must each be refused or handled as the
docstring there says. The --drop/--prune rewrite (#1201) must refuse a drop
or a write that loses an unprotected global's row. A reviewed row's named
reader must be a real non-write use or a file naming the global. The tracked
allow-list is also read for shape. The compiler's format_version, this reader's
FORMAT and the first line docs/GLOBAL_PROTECTION.md quotes must be one number.
"""

import pathlib
import re
import sys

import buildcheck_global_protection as g
from pass_line import report_pass

HEAD = "# takibi globals, format 4; see docs/GLOBAL_PROTECTION.md\n" + "\t".join(g.COLUMNS) + "\n"


def table(*rows):
    return HEAD + "".join("\t".join(r) + "\n" for r in rows)


def row(file, name, protection="none", qualifier="-"):
    return (file, "1", name, "private", qualifier, "usize", protection)


def errors(text, allow):
    allowed, errs = g.parse_allowlist(allow, "allow")
    return errs + g.check(g.globals_of([("t", text)]), allowed)


def refused(fn):
    try:
        fn()
    except g.TableError:
        return True
    return False


def main():
    failures = []
    checked = []

    def expect(what, ok):
        checked.append(what)
        if not ok:
            failures.append(what)

    base = table(row("kernel/a.tkb", "x"), row("kernel/a.tkb", "w", "atomic"))
    expect("listed unprotected global passes", errors(base, "kernel/a.tkb\tx\tddb\n") == [])
    expect("unlisted unprotected global is refused",
           any("shows no protection" in e for e in errors(base, "")))
    expect("protected global listed is stale",
           any("now protected" in e for e in errors(base, "kernel/a.tkb\tx\tr\nkernel/a.tkb\tw\tr\n")))
    expect("deleted global listed is stale",
           any("no longer" in e for e in errors(base, "kernel/a.tkb\tx\tr\nkernel/a.tkb\tgone\tr\n")))
    expect("duplicate row is refused",
           any("duplicate" in e for e in errors(base, "kernel/a.tkb\tx\tr\nkernel/a.tkb\tx\tr\n")))
    expect("row without reader is refused",
           any("want file" in e for e in errors(base, "kernel/a.tkb\tx\t \n")))
    scratch = table(row("kernel/a.tkb", "s", "none", "scratch"), row("kernel/a.tkb", "w", "atomic"))
    expect("scratch global counts as unprotected", errors(scratch, "") != [])
    owned_scratch = table(row("kernel/a.tkb", "s", "slot_owned", "scratch"),
                          row("kernel/a.tkb", "w", "atomic"))
    expect("slot-owned scratch needs no exception", errors(owned_scratch, "") == [])
    expect("a slot-owned scratch exception is stale",
           any("now protected" in e for e in errors(owned_scratch, "kernel/a.tkb\ts\tr\n")))
    atomic_scratch = table(row("kernel/a.tkb", "s", "atomic", "scratch"))
    expect("another protection class does not imply slot ownership",
           errors(atomic_scratch, "") != [])
    tests = table(row("kernel/tests/t.tkb", "x"), row("kernel/models/m.tkb", "y"),
                  row("kernel/a.tkb", "w", "atomic"))
    expect("test and model globals are not production", errors(tests, "") == [])
    expect("two tables are unioned", len(g.globals_of(
        [("q", table(row("kernel/a.tkb", "x"))), ("r", table(row("kernel/a.tkb", "x")))])) == 1)
    expect("empty table is refused", refused(lambda: g.globals_of([("t", HEAD)])))
    expect("no production rows is refused",
           refused(lambda: g.globals_of([("t", table(row("kernel/tests/t.tkb", "x")))])))
    # GitHub issue #2138: a class that rests on one program's uses.
    published = table(row("kernel/a.tkb", "r", "publish"))
    reached = table(row("kernel/a.tkb", "r"))
    expect("a publish global needs no row", errors(published, "") == [])
    for name, order in (("first", (reached, published)), ("last", (published, reached))):
        expect(f"one kernel without the class is enough to refuse, table {name}",
               g.globals_of([(str(i), t) for i, t in enumerate(order)])[
                   ("kernel/a.tkb", "r")]["protection"] == "none")
    expect("the old scoped publication class is refused",
           refused(lambda: g.parse_table(
               table(row("kernel/a.tkb", "r", "exception_publication")), "t")))
    expect("other format is refused",
           refused(lambda: g.parse_table(HEAD.replace("format 4", "format 1"), "t")))
    # GitHub issue #769: format 2's uses table follows the rows.
    expect("the uses table after the rows is not read as globals",
           len(g.parse_table(table(row("kernel/a.tkb", "x", "atomic"))
                             + "# uses\nfile\tline\tname\tkind\tfunction\n"
                             + "kernel/a.tkb\t3\tx\tread\tf\n", "t")) == 1)
    expect("unknown class is refused",
           refused(lambda: g.parse_table(table(row("kernel/a.tkb", "x", "locked")), "t")))

    expect("handle class is accepted without an allowlist row",
           errors(table(row("kernel/a.tkb", "h", "handle")), "") == [])
    expect("a protected handle's old row is stale",
           any("now protected" in e for e in errors(
               table(row("kernel/a.tkb", "h", "handle")), "kernel/a.tkb\th\treader\n")))

    # 2026-11-08 #1159 (3A): a listed usize is debugger_set; an aggregate,
    # an unlisted name or, since #2138, a listed bool is not.
    arms = table(row("kernel/a.tkb", "arm"), row("kernel/a.tkb", "free"),
                 ("kernel/a.tkb", "1", "flag", "private", "-", "bool", "none"),
                 ("kernel/a.tkb", "1", "big", "private", "-", "Rec", "none"))
    armed = g.globals_of([("t", arms)], debugger_set={"arm", "big", "flag"})
    expect("a listed scalar is debugger_set",
           armed[("kernel/a.tkb", "arm")]["protection"] == "debugger_set")
    expect("an unlisted scalar stays unprotected",
           armed[("kernel/a.tkb", "free")]["protection"] == "none")
    expect("a listed bool stays unprotected",
           armed[("kernel/a.tkb", "flag")]["protection"] == "none")
    expect("a listed aggregate stays unprotected",
           armed[("kernel/a.tkb", "big")]["protection"] == "none")

    # GitHub issue #1201: the --drop/--prune rewrite.
    moved = table(row("kernel/a.tkb", "x"), row("kernel/a.tkb", "w", "atomic"),
                  row("kernel/b.tkb", "x", "atomic"))
    found = g.globals_of([("t", moved)])
    allow = "# head\nkernel/a.tkb\tx\tr\nkernel/a.tkb\tw\tr\nkernel/b.tkb\tx\tr\n"
    allowed, _ = g.parse_allowlist(allow, "allow")
    keys, errs = g.drop_keys(found, allowed, ["w"])
    expect("drop of a protected global's row is accepted",
           errs == [] and keys == {("kernel/a.tkb", "w")})
    keys, errs = g.drop_keys(found, allowed, ["x"])
    expect("drop of a name an unprotected global still holds is refused",
           any("still an unprotected" in e for e in errs))
    keys, errs = g.drop_keys(found, allowed, ["kernel/b.tkb:x"])
    expect("FILE:NAME drops one file's row", errs == [] and keys == {("kernel/b.tkb", "x")})
    keys, errs = g.drop_keys(found, allowed, ["nothing"])
    expect("drop of an unknown name is refused", any("no row" in e for e in errs))
    expect("prune takes every stale row",
           g.stale_keys(found, allowed) == {("kernel/a.tkb", "w"), ("kernel/b.tkb", "x")})
    kept = g.rewrite_allowlist(allow, found, g.stale_keys(found, allowed))
    expect("rewrite keeps comments and the unprotected row",
           kept == "# head\nkernel/a.tkb\tx\tr\n")
    expect("rewrite that loses an unprotected global's row is refused",
           refused(lambda: g.rewrite_allowlist(allow, found, {("kernel/a.tkb", "x")})))
    expect("rewrite of an emptied list is refused",
           refused(lambda: g.rewrite_allowlist(allow, found, set(allowed))))

    # A named reader must exist; it is not judged correct.
    uses = g.use_readers(g.parse_use_rows(
        table(row("kernel/a.tkb", "x")) + "# uses\nfile\tline\tname\tkind\tfunction\n"
        "kernel/a.tkb\t3\tx\tload\tf\nkernel/a.tkb\t4\tx\twrite\tw\n"
        "kernel/a.tkb\t5\tx\tatomic_store\ts\n", "reader-control"))


    def reader(cell, name="x"):
        return g.reader_errors({("kernel/a.tkb", name): cell}, uses, g.ROOT)

    expect("unreviewed names no reader", reader("unreviewed; no idea") == [])
    expect("a function with a read passes", reader("read-by f: because") == [])
    expect("a missing function is refused", any("no use" in e for e in reader("read-by nope: because")))
    expect("a function that only writes is refused", reader("read-by w: because") != [])
    expect("a function that only atomically stores is refused", reader("read-by s: because") != [])
    expect("one bad name among several is refused", reader("read-by f,nope: because") != [])
    expect("a cell of plain prose is refused", any("neither" in e for e in reader("the debugger")))
    expect("read-by with no reason is refused", any("neither" in e for e in reader("read-by f:")))
    expect("a script naming the global passes",
           reader("read-by scripts/buildcheck_global_protection.py: because", "USES_MARK") == [])
    expect("a script not naming the global is refused",
           reader("read-by scripts/buildcheck_global_protection.py: because", "no_such_word") != [])
    expect("a missing script is refused", reader("read-by scripts/no_such_file: because") != [])
    expect("unreviewed rows are counted", g.unreviewed_count(
        {("a", "x"): "unreviewed", ("a", "y"): "read-by f: why"}) == 1)

    # Type-only lock names emit no use row. Runtime facts must match each
    # wrapper exactly once, with any other kind or caller left visible.
    lock = "scheduled_process_run_lock"
    process = "kernel/kernel/process_run_guard.tkb"
    lock_definition = (process, "10", lock, "public", "-", "Mutex", "composite")
    lock_rows = [
        (process, str(line), lock, "address", function)
        for line, function in enumerate(
            ("process_run_guard_mint_raw", "process_run_guard_release_raw"), 11)
    ]

    def lock_errors(declarations, uses):
        origin = "lock-control"
        facts = table(*declarations) + g.USES_MARK + "\n" + "\t".join(g.USE_COLUMNS) + "\n"
        facts += "".join("\t".join(use) + "\n" for use in uses)
        return g.process_run_lock_errors(g.parse_table(facts, origin),
                                         g.parse_use_rows(facts, origin), origin)

    def lock_test(caption, uses, diagnostic):
        problems = lock_errors([lock_definition], uses)
        expect(caption, len(problems) == 1 and diagnostic in problems[0])

    expect("run-lock wrapper facts pass", lock_errors([lock_definition], lock_rows) == [])
    missing_declaration = lock_errors([row("kernel/a.tkb", "other")], lock_rows)
    expect("missing run-lock declaration is refused",
           len(missing_declaration) == 1 and "must have one declaration" in missing_declaration[0])
    # GitHub issue #2418: only a riscv32 table may lack the lock, and only
    # without a use of it.
    riscv = row("kernel/arch/riscv/a.tkb", "other")
    expect("a riscv32 table without the run lock passes", lock_errors([riscv], []) == [])
    expect("an arm64 table without the run lock is refused",
           lock_errors([row("kernel/a.tkb", "other")], []) != [])
    expect("a riscv32 use without the declaration is refused",
           lock_errors([riscv], lock_rows) != [])
    expect("an unlisted riscv32 global is refused beside an arm64 table", any(
        "kernel/arch/riscv/a.tkb" in e for e in g.check(g.globals_of(
            [("arm64", base), ("riscv32", table(riscv))]), {("kernel/a.tkb", "x"): "ddb"})))
    for kind in ("address", "read", "write"):
        foreign = ("kernel/other.tkb", "17", lock, kind, "other")
        lock_test(f"run-lock foreign {kind} refused", lock_rows + [foreign],
                  f"unexpected {kind} use at kernel/other.tkb:other")
    lock_test("run-lock duplicate wrapper reference refused", lock_rows + [lock_rows[0]],
              "unexpected address use at kernel/kernel/process_run_guard.tkb:process_run_guard_mint_raw")
    lock_test("run-lock missing wrapper reference refused", lock_rows[:-1],
              "missing address use at kernel/kernel/process_run_guard.tkb:process_run_guard_release_raw")
    expect("run-lock missing use table is refused",
           len(g.process_run_lock_errors(
               g.parse_table(table(lock_definition), "lock-control"),
               g.parse_use_rows(table(lock_definition), "lock-control"), "lock-control")) == 2)

    root = pathlib.Path(__file__).resolve().parent.parent
    compiler = re.search(r"^let format_version = (\d+)$",
                         (root / "lib/global_protection.ml").read_text(encoding="utf-8"), re.M)
    documented = re.search(r"^    # takibi globals, format (\d+);",
                           (root / "docs/GLOBAL_PROTECTION.md").read_text(encoding="utf-8"), re.M)
    expect("compiler, reader and document name one format",
           compiler and documented
           and int(compiler[1]) == int(documented[1]) == g.FORMAT)

    tracked, shape = g.parse_allowlist(g.ALLOWLIST.read_text(encoding="utf-8"))
    expect("tracked allow-list is well formed", shape == [])
    if failures:
        for f in failures:
            print(f"FAIL global-protection-controls: {f}", file=sys.stderr)
        return 1
    report_pass("global-protection-controls",
                f"{len(checked)} controls refused or passed as specified; allow-list {len(tracked)} rows",
                rows=len(tracked))
    return 0


if __name__ == "__main__":
    sys.exit(main())
