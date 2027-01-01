#!/usr/bin/env python3
"""Negative controls for buildcheck_global_protection.py (GitHub issue #1012).

The check itself runs in kernelbuild on the compiler's tables; these controls
feed it synthetic tables, so they need no build: a global without a class that
UNSAFE_FORM does not name, a stale row there, a scratch global, a test or model
file, an empty table, another format and an unknown class must each be refused
or handled as the docstring there says. The compiler's format_version, this
reader's FORMAT and the first line docs/GLOBAL_PROTECTION.md quotes must be one
number. The refusal of a global of the class `none` is the compiler's, and
its tests are in test/test_takibi.ml.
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


def errors(text, *unsafe_form):
    return g.check(g.globals_of([("t", text)]), frozenset(unsafe_form))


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
    x = ("kernel/a.tkb", "x")
    expect("a reviewed global inside unsafe passes", errors(base, x) == [])
    expect("another global inside unsafe is refused",
           any("states no protection" in e for e in errors(base)))
    expect("a row for a protected global is stale",
           any("states its protection now" in e
               for e in errors(base, x, ("kernel/a.tkb", "w"))))
    expect("a row for a deleted global is stale",
           any("no production global" in e
               for e in errors(base, x, ("kernel/a.tkb", "gone"))))
    expect("the same name in another file is refused",
           len(errors(base, ("kernel/b.tkb", "x"))) == 2)
    scratch = table(row("kernel/a.tkb", "s", "none", "scratch"), row("kernel/a.tkb", "w", "atomic"))
    expect("scratch global counts as unprotected", errors(scratch) != [])
    owned_scratch = table(row("kernel/a.tkb", "s", "slot_owned", "scratch"),
                          row("kernel/a.tkb", "w", "atomic"))
    expect("slot-owned scratch needs no exception", errors(owned_scratch) == [])
    atomic_scratch = table(row("kernel/a.tkb", "s", "atomic", "scratch"))
    expect("another protection class does not imply slot ownership",
           errors(atomic_scratch) != [])
    tests = table(row("kernel/tests/t.tkb", "x"), row("kernel/models/m.tkb", "y"),
                  row("kernel/a.tkb", "w", "atomic"))
    expect("test and model globals are not production", errors(tests) == [])
    expect("two tables are unioned", len(g.globals_of(
        [("q", table(row("kernel/a.tkb", "x"))), ("r", table(row("kernel/a.tkb", "x")))])) == 1)
    expect("empty table is refused", refused(lambda: g.globals_of([("t", HEAD)])))
    expect("no production rows is refused",
           refused(lambda: g.globals_of([("t", table(row("kernel/tests/t.tkb", "x")))])))
    # GitHub issue #2138: a class that rests on one program's uses.
    published = table(row("kernel/a.tkb", "r", "publish"))
    reached = table(row("kernel/a.tkb", "r"))
    expect("a publish global needs no row", errors(published) == [])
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

    expect("handle class is accepted",
           errors(table(row("kernel/a.tkb", "h", "handle"))) == [])
    expect("the old build admission of root 0 is refused as a class",
           refused(lambda: g.parse_table(
               table(row("kernel/a.tkb", "x", "boot_root_initializer")), "t")))

    # 2026-12-24 #2138, #2490: a word that a debugger or an image patch sets
    # is an AtomicWord; no list grants a plain one a class any more.
    word = "test_reverted_control"
    expect("a word a patch sets is refused while it is plain",
           any(word in e for e in errors(table(row("kernel/a.tkb", word)))))
    expect("the same word as an AtomicWord is accepted",
           errors(table(row("kernel/a.tkb", word, "atomic"))) == [])
    expect("a table that names the retired class is refused",
           refused(lambda: g.parse_table(
               table(row("kernel/a.tkb", word, "debugger_set")), "t")))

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
           lock_errors([row("kernel/arch/arm64/a.tkb", "other")], []) != [])
    expect("a riscv32 use without the declaration is refused",
           lock_errors([riscv], lock_rows) != [])
    expect("an unlisted riscv32 global is refused beside an arm64 table", any(
        "kernel/arch/riscv/a.tkb" in e for e in g.check(g.globals_of(
            [("arm64", base), ("riscv32", table(riscv))]), frozenset({x}))))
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

    # GitHub issue #2785: the plant in the AMD64 boot image's table.
    boot = table(row("kernel/arch/amd64/boot/main.tkb", "t", "region", "region"))
    expect("the AMD64 plant is refused",
           g.amd64_control([("a", base), ("b", boot)]) == (1, []))
    expect("inputs without the AMD64 boot image fail its control",
           g.amd64_control([("a", base)])[1] != [])

    root = pathlib.Path(__file__).resolve().parent.parent
    compiler = re.search(r"^let format_version = (\d+)$",
                         (root / "lib/global_protection.ml").read_text(encoding="utf-8"), re.M)
    documented = re.search(r"^    # takibi globals, format (\d+);",
                           (root / "docs/GLOBAL_PROTECTION.md").read_text(encoding="utf-8"), re.M)
    expect("compiler, reader and document name one format",
           compiler and documented
           and int(compiler[1]) == int(documented[1]) == g.FORMAT)

    if failures:
        for f in failures:
            print(f"FAIL global-protection-controls: {f}", file=sys.stderr)
        return 1
    report_pass("global-protection-controls",
                f"{len(checked)} controls refused or passed as specified",
                controls=len(checked))
    return 0


if __name__ == "__main__":
    sys.exit(main())
