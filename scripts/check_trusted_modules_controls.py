#!/usr/bin/env python3
"""Controls for scripts/check_trusted_modules.py (GitHub issue #1622).

Each case breaks one rule on a synthetic tree and table and expects the
refusal, so a rule that stops firing fails here rather than letting an
unsafe block, raw pointer cast or extern spread outside the listed modules.
"""

import tempfile
from pathlib import Path

import trusted_modules
from pass_line import CaseCount, report_pass

CASES = CaseCount()
LISTED = "kernel/mm/listed.tkb"
OTHER = "kernel/kernel/other.tkb"
SOURCE = ("extern fn f() -> u64;\n"
          "fn g(a: u64) -> u64 { unsafe { let p = a as *u64; } return 0; }\n"
          "// as *u8 in a comment counts, like the inventory\n")


def run(files: dict[str, str], table: str) -> list[str]:
    CASES.note()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text, encoding="ascii")
        (root / "kernel/build/x").mkdir(parents=True, exist_ok=True)
        (root / "kernel/build/x/gen.tkb").write_text(SOURCE, encoding="ascii")
        (root / "t.tsv").write_text(table, encoding="ascii")
        found = trusted_modules.measure(root)
        rows, problems = trusted_modules.read_table(root / "t.tsv")
        saved = trusted_modules.REPO_ROOT
        trusted_modules.REPO_ROOT = root
        try:
            return problems + trusted_modules.problems(found, rows)
        finally:
            trusted_modules.REPO_ROOT = saved


def expect(found: list[str], needle: str, case: str) -> None:
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a refusal naming {needle!r}, got {found}")


ROW = f"{LISTED}\t1\t2\t1\treason\n"
if run({LISTED: SOURCE}, ROW):
    raise SystemExit("a listed module at its row was refused (kernel/build "
                     "must be skipped)")
expect(run({LISTED: SOURCE, OTHER: "fn h(a: u64) { let p = a as *u8; }\n"}, ROW),
       f"{OTHER}: 1 casts and no row", "a raw pointer cast outside the list")
expect(run({LISTED: SOURCE, OTHER: "extern symbol s: u8;\n"}, ROW),
       f"{OTHER}: 1 externs and no row", "an extern outside the list")
expect(run({LISTED: SOURCE, OTHER: "fn h() { unsafe { x[0]; } }\n"}, ROW),
       f"{OTHER}: 1 unsafe and no row", "an unsafe block outside the list")
if run({LISTED: SOURCE, OTHER: "// unsafe { } in a comment\nfn h() {}\n"}, ROW):
    raise SystemExit("an unsafe block in a comment was counted")
expect(run({LISTED: SOURCE + "extern fn k();\n"}, ROW), "2 externs, over its row of 1",
       "a count over its row")
expect(run({LISTED: SOURCE}, f"{LISTED}\t1\t3\t1\treason\n"),
       "2 casts, under its row of 3", "a count under its row")
expect(run({LISTED: SOURCE}, ROW + f"{OTHER}\t0\t1\t0\tgone\n"),
       "no longer exists", "a row for a deleted file")
expect(run({LISTED: SOURCE}, ROW + f"{OTHER}\t0\t0\t0\tzero\n"),
       "a row of zero", "a zero row")
expect(run({LISTED: SOURCE}, ROW + ROW), "appears twice", "a duplicate row")
expect(run({LISTED: SOURCE}, f"{LISTED}\t1\t2\t1\n"), "tab separated",
       "a row without a reason")

with tempfile.TemporaryDirectory() as temporary:
    CASES.note()
    table = Path(temporary) / "t.tsv"
    table.write_text("# header\n" + f"{LISTED}\t3\t1\t1\tr\n{OTHER}\t1\t1\t0\tr\n",
                     encoding="ascii")
    changed = trusted_modules.lower(table, {LISTED: (1, 2, 1)})
    text = table.read_text(encoding="ascii")
    if (changed != [f"{LISTED}: 3/1/1 -> 1/1/1", f"{OTHER}: 1/1/0 -> 0/0/0"]
            or text != f"# header\n{LISTED}\t1\t1\t1\tr\n"):
        raise SystemExit(f"--lower must lower, never raise, and drop a zero "
                         f"row: {changed} {text!r}")

report_pass("trusted-modules-control",
            f"{CASES.ran} case(s) of the trusted-module list and ratchet",
            cases=CASES.ran)
