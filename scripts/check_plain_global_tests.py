#!/usr/bin/env python3
"""The list of compiler tests with an unprotected global only shrinks (#2138).

test/plain_global_tests.tsv lists the cases of test/test_takibi.ml that broke
the global protection rule when it became the default there. The test program
itself refuses a case that its row does not describe, or that has a plain
global and no row. This check compares the list with the one at the merge base
with origin/main, and refuses a new row and a row with more programs. A base
without the list is the branch that adds it. In a repository without a remote,
such as the copy that slowcheck_relayout_fragility.py makes, there is nothing
to compare with; with a remote, a missing merge base is a failure.

A program may move from accepted to refused when the compiler gets a new rule,
so the sum of the two numbers is what must not grow.
"""
import re
import subprocess
import sys
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parents[1]
LIST = "test/plain_global_tests.tsv"
ROW = re.compile(r"(0|[1-9]\d*)\t(0|[1-9]\d*)\t(\S(?:[^\t]*\S)?)")


def parse(text: str) -> tuple[dict[str, tuple[int, int]], list[str]]:
    rows: dict[str, tuple[int, int]] = {}
    problems = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        match = ROW.fullmatch(line)
        if not match:
            problems.append(f"{LIST}:{number}: not `accepted, refused, test name`: {line}")
        elif match[3] in rows:
            problems.append(f"{LIST}:{number}: a second row for: {match[3]}")
        else:
            rows[match[3]] = (int(match[1]), int(match[2]))
    return rows, problems


def compare(now: str, base: str | None) -> list[str]:
    """What is wrong with the list [now]; [base] is None before the list."""
    rows, problems = parse(now)
    if base is None:
        return problems
    before = parse(base)[0]
    for name, numbers in rows.items():
        if name not in before:
            problems.append(f"new row, but a new test protects its globals: {name}")
        elif sum(numbers) > sum(before[name]):
            problems.append(f"{sum(before[name])} programs before, {sum(numbers)} now; "
                            f"protect the new global: {name}")
    return problems


def base_list(root: Path) -> tuple[str | None, str]:
    """The list at the merge base with origin/main, and a note when there is none."""
    def git(*args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["git", *args], cwd=root, capture_output=True, text=True)

    remotes = git("remote")
    if remotes.returncode == 0 and not remotes.stdout.strip():
        return None, "; not compared, this repository has no remote"
    base = git("merge-base", "origin/main", "HEAD")
    if base.returncode:
        raise SystemExit("FAIL plain-global-tests: no merge base with origin/main, so "
                         f"nothing shows that the list did not grow: {base.stderr.strip()}")
    commit = base.stdout.strip()
    names = git("ls-tree", "--name-only", commit, "--", LIST)
    if names.returncode:
        raise SystemExit(f"FAIL plain-global-tests: {names.stderr.strip()}")
    if not names.stdout.strip():
        return None, "; the base has no list yet"
    shown = git("show", f"{commit}:{LIST}")
    if shown.returncode:
        raise SystemExit(f"FAIL plain-global-tests: {shown.stderr.strip()}")
    return shown.stdout, ""


def main() -> int:
    path = ROOT / LIST
    base, note = base_list(ROOT)
    if not path.exists():
        print(f"FAIL plain-global-tests: {LIST} is missing")
        return 1
    now = path.read_text(encoding="ascii")
    problems = compare(now, base)
    for problem in problems:
        print(f"FAIL plain-global-tests: {problem}")
    if problems:
        return 1
    rows = parse(now)[0].values()
    accepted = [a for a, _ in rows if a]
    refused = [r for a, r in rows if not a]
    report_pass("plain-global-tests",
                f"{len(accepted)} tests with {sum(a for a, _ in rows)} accepted programs, and "
                f"{len(refused)} that only expect another error, of {sum(r for _, r in rows)} "
                "refused programs, still have a plain global" + note,
                bytes=len(now))
    return 0


if __name__ == "__main__":
    sys.exit(main())
