#!/usr/bin/env python3
"""Planted controls for check_tick_width.py (GitHub issue #1560).

Each case builds a temporary root holding one clean neutral file, plants one
more file, and runs the check on that root: a counter read narrowed straight
to a usize (or a 32-bit integer) outside kernel/arch must be refused, and a
u64 read, a bounded difference, a comment, or the same text inside
kernel/arch must pass.
"""

from __future__ import annotations

import contextlib
import io
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass
import check_tick_width as checker

CASES = CaseCount()

REFUSED = [
    # (planted file, body, the narrowing the refusal must name)
    ("kernel/kernel/planted.tkb", "fn f() -> usize { return read_cntpct() as usize; }\n",
     "read_cntpct() as usize"),
    ("kernel/net/planted.tkb", "fn f() { uart_put_udec(read_cntfrq() as usize); }\n",
     "read_cntfrq() as usize"),
    ("kernel/printk/planted.tkb", "fn f() -> usize { return counter_read()  as  usize; }\n",
     "counter_read()  as  usize"),
    ("linux_user/planted/planted.tkb", "fn f() -> u32 { return counter_read_ordered() as u32; }\n",
     "counter_read_ordered() as u32"),
]

ACCEPTED = [
    ("kernel/kernel/planted.tkb", "fn f() -> u64 { return counter_read(); }\n"),
    ("kernel/mm/planted.tkb", "fn f(s: i64) -> usize { return (read_cntpct() - s) as usize; }\n"),
    ("kernel/net/planted.tkb", "fn f() -> i64 { return counter_read_ordered() as i64; }\n"),
    ("kernel/kernel/planted.tkb", "// read_cntpct() as usize\nfn f() {}\n"),
    ("kernel/arch/arm64/kernel/planted.tkb", "fn f() -> usize { return read_cntpct() as usize; }\n"),
]


class Result:
    def __init__(self, returncode: int, stdout: str):
        self.returncode = returncode
        self.stdout = stdout


def run(relative: str, body: str) -> Result:
    CASES.note()
    with tempfile.TemporaryDirectory(prefix="takibi-tick-width-") as directory:
        root = Path(directory)
        neutral = root / "kernel/neutral.tkb"
        neutral.parent.mkdir(parents=True)
        neutral.write_text("fn g() -> u64 { return counter_read(); }\n", encoding="ascii")
        (root / "linux_user").mkdir()
        planted = root / relative
        planted.parent.mkdir(parents=True, exist_ok=True)
        planted.write_text(body, encoding="ascii")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = checker.check(root)
        return Result(code, output.getvalue())


def main() -> int:
    failures = []
    for relative, body, expected in REFUSED:
        result = run(relative, body)
        if result.returncode == 0 or f"{relative}:" not in result.stdout or expected not in result.stdout:
            failures.append(f"planted {expected!r} in {relative} was not refused:\n{result.stdout}")
    for relative, body in ACCEPTED:
        result = run(relative, body)
        if result.returncode != 0:
            failures.append(f"legal read in {relative} was refused:\n{result.stdout}")
    if failures:
        print("FAIL tick-width controls:")
        for failure in failures:
            print(f"  {failure}")
        return 1
    report_pass("tick-width controls",
                f"{len(REFUSED)} planted narrowed counter reads refused and "
                f"{len(ACCEPTED)} legal reads accepted",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
