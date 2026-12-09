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
    if failures:
        print("FAIL arch-neutral-uses:")
        for failure in failures:
            print(f"  {failure}")
        print('Name the file as use "kernel/arch/@/..." (GitHub issue #1561): '
              "the compile's --arch-dir selects the architecture tree.")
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
