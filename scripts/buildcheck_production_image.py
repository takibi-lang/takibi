#!/usr/bin/env python3
"""A production image links no kernel-test file.

GitHub issue #1630 (maintainer decision D43 (C)): each platform has a
production root, kernel/platform/<platform>/production.tkb, which boots
without the self-test driver, the boot probes and the ext2 fixture. Every
land builds it, and this check reads the depfile the build just wrote: the
compiled `use` closure, which is every file the program's names can resolve
to. A file that scripts/trust_class.tsv classes as test (kernel-test,
#1621), or one under kernel/tests/, is refused there. GitHub issue #1629
inverted the last production paths that called kernel-test files directly
(the counter hooks): a production file reaches a test fixture only through a
root-supplied hook, which the production root defines itself.

The check is the depfile's, not a boot: no lane runs a production image on
every land (D43). It does not decide that the image works, only that the
test machinery left it.

Usage: buildcheck_production_image.py DEPFILE
"""

import sys
from pathlib import Path

import trust_class
from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent

def compiled(depfile: Path) -> set[str]:
    """The `.tkb` sources on the depfile's first rule line, repo-relative."""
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


def problems(sources: set[str], table: trust_class.Table) -> list[str]:
    found = []
    for name in sorted(sources):
        if name.startswith(trust_class.TEST_TREE):
            found.append(f"{name}: a kernel/tests file in a production image")
        elif name in table.test:
            found.append(f"{name}: a kernel-test file (scripts/trust_class.tsv) "
                         "in a production image; reach it from a test root only")
    return found


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    depfile = Path(argv[1])
    if not depfile.exists():
        print(f"FAIL production-image: {depfile} does not exist", file=sys.stderr)
        return 1
    table, table_errors = trust_class.read_table()
    sources = compiled(depfile)
    errors = table_errors + problems(sources, table)
    if not sources:
        errors.append(f"{depfile}: names no kernel source")
    for error in errors:
        print(f"ERROR production-image: {error}")
    if errors:
        print(f"FAIL production-image: {len(errors)} problem(s)")
        return 1
    report_pass("production-image",
                "the production image links no kernel-test file",
                sources=len(sources))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
