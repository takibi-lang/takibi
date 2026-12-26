#!/usr/bin/env python3
"""Controls for check_plain_global_tests.py on planted lists, and the merge of
two branches that delete neighbouring rows of the real layout."""
import subprocess
import sys
import tempfile
from pathlib import Path

from check_plain_global_tests import LIST, base_list, compare
from pass_line import report_pass

BASE = "# head\n\n1\t0\ta test\n\n2\t1\tb test\n\n0\t3\tc test\n\n"

CASES = (
    ("unchanged", BASE, BASE, None),
    ("first version", BASE, None, None),
    ("row deleted", BASE.replace("1\t0\ta test\n", ""), BASE, None),
    ("number lowered", BASE.replace("2\t1\tb", "0\t1\tb"), BASE, None),
    ("accepted became refused", BASE.replace("2\t1\tb", "1\t2\tb"), BASE, None),
    ("all deleted", "# head\n", BASE, None),
    ("new row", BASE + "1\t0\td test\n", BASE, "new row"),
    ("renamed", BASE.replace("a test", "a test, renamed"), BASE, "new row"),
    ("number raised", BASE.replace("0\t3\tc", "1\t3\tc"), BASE, "3 programs before, 4 now"),
    ("second row", BASE + "1\t0\ta test\n", BASE, "a second row"),
    ("bad row", BASE + "one\t0\ta test\n", BASE, "not `accepted, refused"),
    ("bad first version", BASE + "a test\n", None, "not `accepted, refused"),
)


def merged() -> str:
    """BASE after two sides delete its first and its second row."""
    with tempfile.TemporaryDirectory() as directory:
        names = ("ours", "base", "theirs")
        texts = (BASE.replace("1\t0\ta test\n", ""), BASE, BASE.replace("2\t1\tb test\n", ""))
        for name, text in zip(names, texts):
            (Path(directory) / name).write_text(text)
        result = subprocess.run(["git", "merge-file", "-p", *names], cwd=directory,
                                capture_output=True, text=True)
        return result.stdout if result.returncode == 0 else "conflict"


def repository_problems() -> list[str]:
    """What base_list says of a repository, as it gets a remote and a main."""
    found = []
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)

        def git(*args: str) -> None:
            subprocess.run(["git", "-c", "user.name=control",
                            "-c", "user.email=control@takibi.invalid", *args],
                           cwd=root, check=True, capture_output=True)

        git("init", "-q")
        git("commit", "-q", "--allow-empty", "-m", "before the list")
        if "no remote" not in base_list(root)[1]:
            found.append("a copy without a remote")
        git("remote", "add", "origin", "nowhere")
        try:
            base_list(root)
            found.append("a remote without a main was accepted")
        except SystemExit as refusal:
            if "no merge base" not in str(refusal):
                found.append(str(refusal))
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        if base_list(root) != (None, "; the base has no list yet"):
            found.append("a base before the list")
        (root / LIST).parent.mkdir()
        (root / LIST).write_text(BASE)
        git("add", "-A")
        git("commit", "-q", "-m", "list")
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        (root / LIST).write_text(BASE + "1\t0\tnew\n")
        git("commit", "-q", "-a", "-m", "grown")
        base = base_list(root)[0]
        if base != BASE or not compare((root / LIST).read_text(), base):
            found.append("a committed new row was accepted")
    return found


def main() -> int:
    failed = False
    for problem in repository_problems():
        print(f"FAIL plain-global-tests-controls: {problem}")
        failed = True
    for name, now, base, want in CASES:
        problems = compare(now, base)
        good = not problems if want is None else len(problems) == 1 and want in problems[0]
        if not good:
            print(f"FAIL plain-global-tests-controls: {name}: {problems}")
            failed = True
    if compare(merged(), BASE) or "a test" in merged() or "b test" in merged():
        print("FAIL plain-global-tests-controls: two deletions did not merge: " + merged())
        failed = True
    if failed:
        return 1
    report_pass("plain-global-tests-controls", f"{len(CASES)} planted lists, one merge and "
                "one planted repository",
                cases=len(CASES))
    return 0


if __name__ == "__main__":
    sys.exit(main())
