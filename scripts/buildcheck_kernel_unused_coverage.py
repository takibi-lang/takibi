#!/usr/bin/env python3
"""Every kernel file a target compiles is checked for unused functions, or named as exempt.

GitHub issue #540. The unused-function check reports a function nothing
reads, but only in the files the Makefile passes to `--check-unused-file`.
A hand-written list silently leaves a new file out, and a file left out is
exactly where an accessor nobody calls goes unnoticed, which is what #540 was
filed about.

This reads the depfile the build just wrote for one target's kernel object.
Every `.tkb` in it must appear in KERNEL_UNUSED_CHECKED, in that target's own
list, in the other target's list (a file QEMU links only so the program
resolves is checked on RPi5, where it is used, and the reverse), in
KERNEL_UNUSED_EXEMPT (whose reasons the Makefile states), or in
KERNEL_UNUSED_NO_FUNCTIONS; `_extern.tkb` files are skipped by name. A listed
file the target no longer compiles is also refused, so the lists cannot keep
names that stopped meaning anything.

GitHub issue #2810: a file in KERNEL_UNUSED_NO_FUNCTIONS must define no
function. The compiler's own list of the functions that the source defines,
source-signatures.tsv beside the depfile, says which file defines one, so a
function added to such a file is refused instead of never being checked. The
controls at the end of each run plant such a function and require the refusal.

The AMD64 boot image (#2778) is a third target: its own list is
KERNEL_UNUSED_CHECKED_AMD64, and a file it shares with the arm64 kernels
(kernel/printk/number.tkb) is checked there.

Usage: buildcheck_kernel_unused_coverage.py qemu|rpi5|amd64 DEPFILE
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
# target -> the other targets whose own list may check a file it compiles.
OTHERS = {"qemu": ("rpi5",), "rpi5": ("qemu",), "amd64": ("qemu", "rpi5")}


def makefile_list(makefile: str, name: str) -> set[str]:
    match = re.search(rf"^{name} :=((?:.*\\\n)*.*)$", makefile, re.M)
    if match is None:
        raise SystemExit(f"FAIL kernel-unused-coverage: Makefile has no {name}")
    return set(match.group(1).replace("\\\n", " ").split())


def compiled(depfile: Path) -> set[str]:
    first = depfile.read_text().replace("\\\n", " ").split("\n", 1)[0]
    _, _, prerequisites = first.partition(":")
    result = set()
    for word in prerequisites.split():
        path = Path(word)
        if path.is_absolute():
            try:
                path = path.relative_to(ROOT)
            except ValueError:
                continue
        text = path.as_posix()
        if text.startswith("kernel/") and text.endswith(".tkb"):
            result.add(text)
    return result


def defining_files(table: Path) -> set[str]:
    """The files that define a function, from the compiler's source list."""
    lines = table.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0].split("\t")[:3] != ["file", "line", "name"]:
        raise SystemExit(f"FAIL kernel-unused-coverage: {table} has not the "
                         "columns file, line, name")
    files = {line.split("\t")[0] for line in lines[1:]}
    if not files:
        raise SystemExit(f"FAIL kernel-unused-coverage: {table} names no function")
    return files


def judge(target: str, units: set[str], lists: dict[str, set[str]],
          defining: set[str]) -> list[str]:
    checked = lists["checked"]
    exempt = lists["exempt"]
    no_functions = lists["no_functions"]
    problems = []
    for path in sorted(units - checked - lists["elsewhere"] - exempt - no_functions):
        problems.append(f"{path} is compiled into the {target} kernel and is in "
                        "no list: check it, or say in the Makefile why not")
    for path in sorted(checked - units):
        problems.append(f"{path} is listed as checked for {target} but that "
                        "kernel does not compile it")
    for path in sorted(checked & (exempt | no_functions)):
        problems.append(f"{path} is both checked and exempt")
    for path in sorted(no_functions & defining):
        problems.append(f"{path} is in KERNEL_UNUSED_NO_FUNCTIONS and defines a "
                        "function: move it to a KERNEL_UNUSED_CHECKED list")
    return problems


def controls(target: str, units: set[str], lists: dict[str, set[str]],
             defining: set[str]) -> int:
    """Each planted error must add its own refusal to the real inputs."""
    path = "kernel/planted.tkb"
    listed = dict(lists, no_functions=lists["no_functions"] | {path})
    planted = [
        ("a function in a file that is listed as defining none",
         judge(target, units | {path}, listed, defining | {path}),
         f"{path} is in KERNEL_UNUSED_NO_FUNCTIONS and defines a function"),
        ("a compiled file in no list",
         judge(target, units | {path}, lists, defining),
         f"{path} is compiled into"),
    ]
    for name, problems, expected in planted:
        if not any(problem.startswith(expected) for problem in problems):
            raise SystemExit(f"FAIL kernel-unused-coverage: control passed: {name}")
    return len(planted)


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] not in OTHERS:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    target = sys.argv[1]
    makefile = (ROOT / "Makefile").read_text(encoding="utf-8")
    checked = makefile_list(makefile, f"KERNEL_UNUSED_CHECKED_{target.upper()}")
    elsewhere = set()
    for other in OTHERS[target]:
        elsewhere |= makefile_list(makefile, f"KERNEL_UNUSED_CHECKED_{other.upper()}")
    shared = makefile_list(makefile, "KERNEL_UNUSED_CHECKED")
    # KERNEL_UNUSED_CHECKED is passed to both arm64 compiles, not to AMD64's.
    if target == "amd64":
        elsewhere |= shared
    else:
        checked |= shared
    exempt = makefile_list(makefile, "KERNEL_UNUSED_EXEMPT")
    no_functions = makefile_list(makefile, "KERNEL_UNUSED_NO_FUNCTIONS")
    depfile = Path(sys.argv[2])
    units = {path for path in compiled(depfile)
             if not path.endswith("_extern.tkb")}
    defining = defining_files(depfile.parent / "source-signatures.tsv")
    lists = {"checked": checked, "elsewhere": elsewhere, "exempt": exempt,
             "no_functions": no_functions}

    problems = judge(target, units, lists, defining)
    if problems:
        for problem in problems:
            print(f"ERROR kernel-unused-coverage: {problem}")
        print(f"FAIL kernel-unused-coverage: {target}")
        return 1
    refused = controls(target, units, lists, defining)
    report_pass("kernel-unused-coverage",
                f"{target}: all {len(units)} compiled kernel files are checked "
                f"for unused functions here ({len(units & checked)}), on the "
                f"other target ({len(units & elsewhere)}), or exempt for a "
                f"stated reason; {len(units & no_functions)} define no "
                f"function; {refused} controls rejected",
                files=len(units), checked=len(units & checked))
    return 0


if __name__ == "__main__":
    sys.exit(main())
