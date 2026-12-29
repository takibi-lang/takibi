#!/usr/bin/env python3
"""Positive and negative controls for check_busybox_applet_table.py."""

from __future__ import annotations

import contextlib
import io
import pathlib
import sys
import tempfile

sys.dont_write_bytecode = True
import check_busybox_applet_table as check  # noqa: E402
from pass_line import CaseCount, report_pass  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[1]
TABLE = ROOT / "docs/compatibility/busybox-applets.tsv"
NAMES = ROOT / "docs/compatibility/busybox-applet-names.txt"
SYSCALLS = ROOT / "kernel/SYSCALLS.md"
CASES = CaseCount()


def run(table: pathlib.Path, names: pathlib.Path = NAMES,
        syscalls: pathlib.Path = SYSCALLS) -> tuple[int, str]:
    CASES.note()
    output = io.StringIO()
    with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
        try:
            status = check.check(table, names, syscalls)
        except (OSError, ValueError) as error:
            print(f"FAIL busybox-applet-table: {error}")
            status = 1
    return status, output.getvalue()


def rewrite(source: str, old: str, new: str) -> str:
    if source.count(old) != 1:
        raise SystemExit(f"control fixture text occurs {source.count(old)} times: {old!r}")
    return source.replace(old, new)


def expect_failure(result: tuple[int, str], needle: str) -> None:
    status, output = result
    if status == 0:
        raise SystemExit("negative busybox table control unexpectedly passed:\n" + output)
    if needle not in output:
        raise SystemExit(
            f"negative busybox table control missed {needle!r}:\n" + output)


def main() -> int:
    status, output = run(TABLE)
    if status != 0:
        raise SystemExit("positive busybox applet table control failed:\n" + output)
    table_text = TABLE.read_text(encoding="ascii")
    names_text = NAMES.read_text(encoding="ascii")
    with tempfile.TemporaryDirectory(prefix="takibi-busybox-table-") as tmp:
        temp = pathlib.Path(tmp)
        # A missing name.
        lines = table_text.splitlines()
        missing = temp / "missing.tsv"
        missing.write_text("\n".join(
            line for line in lines if not line.startswith("cat\tA\t")
        ) + "\n", encoding="ascii")
        expect_failure(run(missing), "missing cat")

        # An extra name not in the pinned list.
        extra = temp / "extra.tsv"
        extra.write_text(table_text + "not-an-applet\tC\tno such facility\t-\t-\t-\n",
                         encoding="ascii")
        expect_failure(run(extra), "extra not-an-applet")

        # An invalid class.
        bad_class = temp / "bad-class.tsv"
        bad_class.write_text(rewrite(table_text, "\ncat\tA\t", "\ncat\tD\t"),
                             encoding="ascii")
        expect_failure(run(bad_class), "class 'D'")

        # A class B row without an issue.
        b_no_issue = temp / "b-no-issue.tsv"
        b_no_issue.write_text(rewrite(
            table_text,
            "\ngetty\tB\tjob control or sessions on a terminal\t#1001 #2690 #2849\t",
            "\ngetty\tB\tjob control or sessions on a terminal\t-\t"),
            encoding="ascii")
        expect_failure(run(b_no_issue), "class B applet getty names no issue")

        # A class A row whose unsupported call has no issue.
        a_no_issue = temp / "a-no-issue.tsv"
        a_no_issue.write_text(rewrite(
            table_text, "\nchroot\tA\tmust work\t#2641\t",
            "\nchroot\tA\tmust work\t-\t"), encoding="ascii")
        expect_failure(run(a_no_issue), "class A applet chroot calls chroot with no issue")

        # A class C row without a reason.
        c_no_reason = temp / "c-no-reason.tsv"
        c_no_reason.write_text(rewrite(
            table_text,
            "\nacpid\tC\tno ACPI power-management event device\t",
            "\nacpid\tC\t\t"), encoding="ascii")
        expect_failure(run(c_no_reason), "acpid (C) has no reason")

        # A malformed issue reference.
        bad_issue = temp / "bad-issue.tsv"
        bad_issue.write_text(rewrite(
            table_text, "\nchroot\tA\tmust work\t#2641\t",
            "\nchroot\tA\tmust work\t2641\t"), encoding="ascii")
        expect_failure(run(bad_issue), "malformed issue reference")

        # The names file itself must match the table too.
        names_missing = temp / "names-missing.txt"
        names_missing.write_text("\n".join(
            name for name in names_text.splitlines() if name != "cat") + "\n",
            encoding="ascii")
        expect_failure(run(TABLE, names=names_missing), "extra cat")

    report_pass(
        "busybox-applet-table controls",
        "positive passed; missing, extra, bad class, missing reason, "
        "missing issue and malformed issue controls failed",
        cases=CASES.ran,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
