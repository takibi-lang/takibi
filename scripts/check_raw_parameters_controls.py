#!/usr/bin/env python3
"""Controls for scripts/check_raw_parameters.py (GitHub issue #2137)."""

from check_raw_parameters import problems, source_files
from pass_line import CaseCount, report_pass

CASES = CaseCount()
PATH = "kernel/lib/x.tkb"


def expect(source: str, table: str, needle: str | None) -> None:
    CASES.note()
    found = problems({PATH: source}, table)
    if needle is None and found:
        raise SystemExit(f"refused without cause: {found}")
    if needle is not None and not any(needle in problem for problem in found):
        raise SystemExit(f"expected a refusal with {needle!r}, got {found}")


ROW = f"{PATH}\tput\ttext\treason\n"
expect("fn put(text: *u8) {}\n", ROW, None)
# A new raw parameter, in each place a type can hold one.
for parameter in ("p: *Pool", "p: borrow *Pool", "p: sink *Device", "n: usize, p: *u8",
                  "p: [*u8; 4]", "f: fn(*u8) -> bool", "p: Table(*u8)"):
    expect(f"fn take({parameter}) {{}}\n", "", "and no row")
    expect(f"private inline fn take(\n        {parameter}) {{}}\n", "", "and no row")
# What has a rule of its own, or names an object.
for source in ("unsafe fn take(p: *Pool) {}\n", "inline unsafe fn take(p: *Pool) {}\n",
               "extern fn take(p: *Pool);\n", "fn take(p: *io Regs) {}\n",
               "fn take(p: &Pool, q: &mut Pool, s: []const u8, n: usize) {}\n",
               "fn take(n: [u8; 2 * SIZE]) {}\n",
               "// fn take(p: *Pool) {}\nfn other() -> *u8 { return at(1 as *u8); }\n"):
    expect(source, "", None)
expect("fn put(text: *u8, more: *u8) {}\n", ROW, "its row in")
expect("unsafe fn put(text: *u8) {}\n", ROW, "remove the row")
expect("", ROW, "remove the row")
expect("fn put(text: *u8) {}\n", ROW + ROW, "two rows")
expect("fn put(text: *u8) {}\n", f"{PATH}\tput\ttext\t\n", "a row is")

# Both trees are scanned, the template too.
CASES.note()
paths = {str(path) for path in source_files()}
for wanted in ("kernel/mm/page.tkb", "linux_user/mem/mem.tkb",
               "linux_user/pool_space_replay/region_replay.tkb.in"):
    if wanted not in paths:
        raise SystemExit(f"not scanned: {wanted}")

report_pass("raw-parameters controls",
            "a new, changed or marked raw pointer parameter and a stale, double or "
            "reasonless row are refused", cases=CASES.ran)
