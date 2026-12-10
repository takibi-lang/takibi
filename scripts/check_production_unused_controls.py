#!/usr/bin/env python3
"""Controls for buildcheck_production_unused.py (GitHub issue #1638).

On a planted table and planted unused.tsv lists: an equal list passes, a
file that gained an unused function or has no row is refused, a file whose
count fell is refused until --lower lowers it, --lower never raises a row and
drops a row that reached zero, and the other platform's rows are not read.
"""

import contextlib
import io
import sys
import tempfile
from pathlib import Path

import buildcheck_production_unused as check
from pass_line import report_pass

TABLE = ("# planted\n"
         "qemu\tkernel/a.tkb\t2\n"
         "qemu\tkernel/b.tkb\t1\n"
         "rpi5\tkernel/a.tkb\t9\n")


def run(table: Path, args: list[str]) -> tuple[int, str]:
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = check.main(args, table)
    return code, out.getvalue()


def main() -> int:
    failures, cases = [], 0
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        table = root / "table.tsv"
        unused = root / "unused.tsv"

        def case(name, lines, args_platform, want_code, want_text=""):
            nonlocal cases
            cases += 1
            table.write_text(TABLE)
            unused.write_text("".join(f"{line}\n" for line in lines))
            code, text = run(table, [args_platform, str(unused)])
            if code != want_code or want_text not in text:
                failures.append(f"{name}: exit {code}, output {text!r}")

        equal = ["kernel/a.tkb\tf", "kernel/a.tkb\tg", "kernel/b.tkb\th"]
        case("equal list", equal, "qemu", 0, "PASS")
        case("a rise", equal + ["kernel/b.tkb\ti"], "qemu", 1,
             "kernel/b.tkb: 2 unused function(s) against the row's 1")
        case("a file with no row", equal + ["kernel/c.tkb\tj"], "qemu", 1,
             "kernel/c.tkb: 1 unused function(s) against the row's 0")
        case("a fall", equal[:2], "qemu", 1, "lower it with --lower qemu")
        case("other platform's rows unread", ["kernel/a.tkb\tf"] * 9, "rpi5",
             0, "PASS")

        cases += 1
        table.write_text(TABLE)
        unused.write_text("kernel/a.tkb\tf\nkernel/a.tkb\tg\nkernel/a.tkb\tk\n")
        run(table, ["--lower", "qemu", str(unused)])
        lowered = table.read_text()
        if ("qemu\tkernel/a.tkb\t2\n" not in lowered
                or "kernel/b.tkb" in lowered
                or "rpi5\tkernel/a.tkb\t9\n" not in lowered):
            failures.append(f"--lower: {lowered!r}")
    for failure in failures:
        print(f"ERROR production-unused controls: {failure}")
    if failures:
        print(f"FAIL production-unused controls: {len(failures)} case(s)")
        return 1
    report_pass("production-unused controls",
                "a rise, a file with no row and an unlowered fall are refused; "
                "--lower never raises and drops zero rows; platforms stay apart",
                cases=cases)
    return 0


if __name__ == "__main__":
    sys.exit(main())
