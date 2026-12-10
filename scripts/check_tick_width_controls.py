#!/usr/bin/env python3
"""Planted controls for check_tick_width.py (GitHub issue #1560).

Each case builds a temporary root holding one clean neutral file, plants one
more file, and runs the check on that root: a counter read narrowed straight
to a usize (or a 32-bit integer) outside kernel/arch must be refused, and a
u64 read, a bounded difference, a comment, or the same text inside
kernel/arch must pass. GitHub issue #1646: the AArch64 names outside
kernel/arch and a narrowing through a local bound to a read are refused; a
local holding a difference, or a name reused in another function, passes.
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
    # GitHub issue #1646: the AArch64 names outside kernel/arch, even as u64.
    ("kernel/net/planted.tkb", "fn f() -> u64 { return read_cntpct() as u64; }\n",
     "read_cntpct() outside kernel/arch"),
    ("kernel/lib/planted.tkb", "fn f() -> i64 { return read_cntfrq(); }\n",
     "read_cntfrq() outside kernel/arch"),
    # GitHub issue #1646: narrowing through a local, tcp_retx_pass_due's
    # pre-#1560 shape, by `let` and by a later assignment.
    ("kernel/net/planted.tkb",
     "fn f(due: usize) -> bool {\n    let now: u64 = counter_read();\n"
     "    return (now as usize) >= due;\n}\n",
     "now as usize (a counter read, bound on line 2)"),
    ("kernel/kernel/planted.tkb",
     "fn f() -> u32 {\n    let mut t: u64 = 0;\n    t = counter_frequency();\n"
     "    return t as u32;\n}\n",
     "t as u32 (a counter read, bound on line 3)"),
]

ACCEPTED = [
    ("kernel/kernel/planted.tkb", "fn f() -> u64 { return counter_read(); }\n"),
    ("kernel/mm/planted.tkb", "fn f(s: u64) -> usize { return (counter_read() - s) as usize; }\n"),
    ("kernel/net/planted.tkb", "fn f() -> i64 { return counter_read_ordered() as i64; }\n"),
    ("kernel/kernel/planted.tkb", "// read_cntpct() as usize\nfn f() {}\n"),
    ("kernel/arch/arm64/kernel/planted.tkb", "fn f() -> usize { return read_cntpct() as usize; }\n"),
    # A local holding a bounded difference, a local narrowed in another
    # function than the one that bound it, and a cast that keeps 64 bits.
    ("kernel/mm/planted.tkb",
     "fn f(s: u64) -> usize {\n    let spent: u64 = counter_read() - s;\n"
     "    return spent as usize;\n}\n"),
    ("kernel/mm/planted.tkb",
     "fn f() -> u64 {\n    let now: u64 = counter_read();\n    return now;\n}\n"
     "fn g(now: u64) -> usize {\n    return (now - 1) as usize;\n}\n"
     "fn h(now: usize) -> usize {\n    return now as usize;\n}\n"),
    ("kernel/net/planted.tkb",
     "fn f() -> i64 {\n    let now: u64 = counter_read();\n    return now as i64;\n}\n"),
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
