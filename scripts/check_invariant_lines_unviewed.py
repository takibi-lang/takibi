#!/usr/bin/env python3
"""Known invariant violations must not be asserted as correct by a view.

These lines report measured invariant counts:

    process invariant: REAPED THE CURRENT PROCESS count=26
    process invariant: STALE HANDLE READS count=0

A kernel view compares a filtered slice of the boot log against an expected
file. If a filter captured one of these, the count would have to be written
into that expected file to make the lane pass -- and an expected file is a
statement that the output is CORRECT. Baking a known-nonzero violation in as
correct is the opposite of measuring it, and it would then have to be edited
every time the number moved, which is exactly when somebody stops reading it.

The rule is therefore: report a known violation under a prefix no filter
matches. Once fixed, a filter may capture the line only when its expected file
does not contain the prefix: that asserts absence across both targets.

That rule was applied by hand twice and written in two comments. This makes
it a build failure instead, which matters because the failure mode is silent:
`process table:` and `process invariant:` differ by one word, and the lane
goes green either way until somebody reads the expected file.

Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only, kernel_tree

KERNEL = pathlib.Path("kernel")
PREFIX = "process invariant: "
# GitHub issue #1697: the line is found by its text, in any string literal
# (kernel_boot_log("..."), kernel_boot_log_text(bs"..."), a table entry),
# never by the call that prints it. Keyed on one call, a rename of that call
# (#1696) left this check passing with "no line emitted" while three were.
EMIT_RE = re.compile(r'"(' + re.escape(PREFIX) + r'(?:\\.|[^"\\])*)"')


def emitted_in(text):
    """(line number, literal) for each emitted invariant line in `text`, and
    the line numbers where the prefix appears outside such a literal: text
    this check would not see, which must fail rather than pass unread."""
    found, unread = [], []
    for number, line in enumerate(code_only(text).splitlines(), 1):
        matches = list(EMIT_RE.finditer(line))
        found.extend((number, match.group(1)) for match in matches)
        if line.count(PREFIX) != len(matches):
            unread.append(number)
    return found, unread


def emitted_lines():
    """Return the emitted invariant lines, the unread prefix sites and the
    number of files scanned."""
    lines, unread = [], []
    scanned = 0
    for path in kernel_tree(KERNEL.parent, "*.tkb"):
        scanned += 1
        found, missed = emitted_in(path.read_text())
        lines.extend((str(path), number, text) for number, text in found)
        unread.extend(f"{path}:{number}" for number in missed)
    return lines, unread, scanned


def controls():
    """Planted sources: each emit form is read, and a prefix the scanner
    cannot read fails instead of passing as 'no line emitted'."""
    for form in ('kernel_boot_log("process invariant: X count=");',
                 'kernel_boot_log_text(bs"process invariant: X count=");',
                 'print_any("process invariant: X count=");'):
        if emitted_in(form) != ([(1, "process invariant: X count=")], []):
            return f"the emit form {form!r} was not read"
    if emitted_in('// process invariant: in a comment\n') != ([], []):
        return "a comment was read as an emitted line"
    if emitted_in('log("cpu0 process invariant: Y");\n')[1] != [1]:
        return "a prefix outside a plain literal passed unread"
    return None


def main():
    problem = controls()
    if problem:
        print(f"FAIL invariant-lines-unviewed: control: {problem}", file=sys.stderr)
        return 1
    emitted, unread, scanned = emitted_lines()
    if unread:
        print("FAIL invariant-lines-unviewed: the prefix appears where this "
              "check cannot read the line: " + ", ".join(unread), file=sys.stderr)
        return 1
    if not emitted:
        # Not a failure: the invariants may all have reached zero and had
        # their lines removed. Say so rather than passing silently, because
        # "no such line" and "the check stopped looking" read the same.
        report_pass("invariant-lines-unviewed",
                    f"no 'process invariant:' line is emitted by any of "
                    f"{scanned} kernel files; nothing to keep out of a view",
                    files=scanned)
        return 0

    filters = kernel_tree(KERNEL.parent, "views/*.filter")
    if not filters:
        print("FAIL invariant-lines-unviewed: no view filters found, which "
              "cannot be right", file=sys.stderr)
        return 1

    failures = []
    enforced = set()
    for filter_path in filters:
        for number, pattern in enumerate(
                filter_path.read_text().splitlines(), 1):
            pattern = pattern.strip()
            if not pattern:
                continue
            try:
                compiled = re.compile(pattern)
            except re.error:
                continue
            for source, line_number, text in emitted:
                if compiled.search(text):
                    expected_paths = sorted(
                        KERNEL.glob(
                            "tests/*/views/%s.expected" % filter_path.stem))
                    if not expected_paths:
                        failures.append(
                            "%s:%d pattern %r captures %r, emitted at %s:%d, "
                            "but no expected file asserts its absence"
                            % (filter_path, number, pattern, text, source,
                               line_number))
                        continue
                    asserted_by = [
                        path for path in expected_paths
                        if text in path.read_text()
                    ]
                    if asserted_by:
                        failures.append(
                            "%s:%d pattern %r captures %r, emitted at "
                            "%s:%d, and %s asserts it as correct"
                            % (filter_path, number, pattern, text, source,
                               line_number,
                               ", ".join(str(path) for path in asserted_by)))
                    else:
                        enforced.add((source, line_number, text))

    if failures:
        for line in failures:
            print("FAIL invariant-lines-unviewed: " + line, file=sys.stderr)
        return 1

    report_pass("invariant-lines-unviewed",
                "%d report(s), %d enforced by absence and none asserted as "
                "correct across %d view filters"
                % (len(emitted), len(enforced), len(filters)),
                files=scanned, view_filters=len(filters))
    return 0


if __name__ == "__main__":
    sys.exit(main())
