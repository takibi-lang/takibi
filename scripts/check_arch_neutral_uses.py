#!/usr/bin/env python3
"""GitHub issue #1561: arch-neutral code names no specific kernel/arch tree.

A `.tkb` file outside kernel/arch reaches an architecture file only through
the reserved `@` segment (`use "kernel/arch/@/kernel/timer.tkb";`), which
the compile's `--arch-dir` resolves (SPEC.md, lib/use_resolver.ml). A
`use "kernel/arch/arm64/...";` there would tie the file to one architecture
again, and a RISC-V build (#50) would pull the AArch64 file without an error.

Scanned: every tracked-tree `.tkb` under kernel/ and linux_user/ outside
kernel/arch/ and the single-architecture test programs kernel/tests/<arch>_bare/
(#1553, the same exemption as check_arch_system_instructions.py). Only
leading `use "...";` lines are read, which is where the compiler takes
them from; a path in a comment is not a dependency.

The Makefile's `LINUX_USER_EXTRA_SRCS` lists are scanned too (#1971): a
linux_user host test that linked kernel/arch/<arch>/X there reached the
file without a `use`, so the use-closure check asked for a `use` this check
refuses. The one rule: a host test of an architecture's file builds with
that architecture's `ARCH_DIR_FLAGS := --arch-dir kernel/arch/<arch>` and
names the file as `use "kernel/arch/@/..."`, which satisfies both checks.

Usage: check_arch_neutral_uses.py [ROOT]   (default: the checkout)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import per_file

CHECKOUT = Path(__file__).resolve().parent.parent
SCAN_TREES = ("kernel", "linux_user")
ARCH_TREE = "kernel/arch/"
BARE_TEST_TREE = re.compile(r"^kernel/tests/[a-z0-9]+_bare/")
USE = re.compile(r'^use\s+"([^"]*)"\s*;', re.MULTILINE)
SPECIFIC_ARCH = re.compile(r"^kernel/arch/(?!@/)[^/]+/")
EXTRA_SRCS = re.compile(r"^(\S+):\s*LINUX_USER_EXTRA_SRCS\s*:?=(.*)$", re.MULTILINE)


def scan_makefile(root: Path) -> list[str]:
    """LINUX_USER_EXTRA_SRCS entries that name a specific kernel/arch tree."""
    makefile = root / "Makefile"
    if not makefile.exists():
        return []
    text = makefile.read_text(encoding="utf-8")
    found = []
    for match in EXTRA_SRCS.finditer(text):
        line = text.count("\n", 0, match.start()) + 1
        for word in match.group(2).split():
            if SPECIFIC_ARCH.match(word):
                found.append(f"Makefile:{line}: {match.group(1)} LINUX_USER_EXTRA_SRCS {word}")
    return found


@per_file
def scan(relative: str, text: str) -> tuple[int, tuple[str, ...]]:
    arch_uses = 0
    found = []
    for match in USE.finditer(text):
        if match.group(1).startswith("kernel/arch/@/"):
            arch_uses += 1
        elif SPECIFIC_ARCH.match(match.group(1)):
            line = text.count("\n", 0, match.start()) + 1
            found.append(f'{relative}:{line}: use "{match.group(1)}"')
    return arch_uses, tuple(found)


def check(root: Path) -> int:
    checked = 0
    arch_uses = 0
    failures: list[str] = []
    for tree in SCAN_TREES:
        for path in sorted((root / tree).rglob("*.tkb")):
            relative = path.relative_to(root).as_posix()
            if relative.startswith(ARCH_TREE) or BARE_TEST_TREE.match(relative):
                continue
            checked += 1
            uses, found = scan(relative, path.read_text(encoding="ascii"))
            arch_uses += uses
            failures.extend(found)
    failures.extend(scan_makefile(root))
    if failures:
        print("FAIL arch-neutral-uses:")
        for failure in failures:
            print(f"  {failure}")
        print('Name the file as use "kernel/arch/@/..." (GitHub issue #1561): '
              "the compile's --arch-dir selects the architecture tree. A linux_user "
              "host test of an arch file sets ARCH_DIR_FLAGS to that arch and "
              "uses the file through kernel/arch/@ instead of "
              "LINUX_USER_EXTRA_SRCS (#1971).")
        return 1
    report_pass("arch-neutral-uses",
                f"{checked} arch-neutral files name no specific kernel/arch tree "
                f"({arch_uses} uses through kernel/arch/@)",
                files=checked, arch_uses=arch_uses)
    return 0


def main() -> int:
    return check(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT)


if __name__ == "__main__":
    raise SystemExit(main())
