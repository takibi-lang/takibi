#!/usr/bin/env python3
"""GitHub issue #2692: neutral kernel code does not read the Device Tree,
and does not name it in what it prints (#2732).

The platform gives neutral code what it needs from its firmware as the types
of kernel/lib/boot_facts.tkb. A neutral file that used the Device Tree reader
again would tie itself to the machines whose firmware passes one, and an x86
build would have nothing to hand it.

Scanned: every `.tkb` under kernel/ outside kernel/boot, kernel/platform,
kernel/arch and kernel/tests. A scanned file may neither `use` a file of
kernel/boot nor name a top-level declaration of kernel/boot/fdt.tkb. The
names are read from that file, so a new one is covered. The `use` rule is
needed beside the name rule because a name reaches a file through any `use`
in its compile. A comment may say what it likes. A string literal may not
name the Device Tree (`DTB`, `Device Tree`, `/chosen`): a machine without one
prints the same lines, so the platform passes the name of its source.

Usage: check_fdt_platform_only.py [ROOT]   (default: the checkout)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, code_skeleton, kernel_tree, per_file

CHECKOUT = Path(__file__).resolve().parent.parent
READER = "kernel/boot/fdt.tkb"
PLATFORM_SIDE = ("kernel/boot/", "kernel/platform/", "kernel/arch/",
                 "kernel/tests/")
USE_BOOT = re.compile(r'^use\s+"(kernel/boot/[^"]*)"\s*;', re.MULTILINE)
DECLARATION = re.compile(
    r"^(?:(?:private|must_use|inline|noinline|linear|affine|opaque)\s+)*"
    r"(?:fn|struct|variant|const|enum)\s+([A-Za-z_][A-Za-z_0-9]*)",
    re.MULTILINE)
WORD = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
# The character literal is matched so that '"' does not start a string.
LITERAL = re.compile(r'''
    "(?:\\.|[^"\\\n])*"
    | '(?:\\.|[^'\\\n])'
''', re.VERBOSE)
TREE_WORDING = re.compile(r"(?<![A-Za-z])dtb(?![A-Za-z])|device[ -]?tree|/chosen",
                          re.IGNORECASE)


@per_file
def declared(text: str) -> frozenset[str]:
    return frozenset(DECLARATION.findall(code_only(text)))


@per_file
def named(text: str, names: frozenset[str]) -> tuple[tuple[str, int], ...]:
    """Each of `names` that the code holds, once, with its first line."""
    code = code_skeleton(text)
    first: dict[str, int] = {}
    for match in WORD.finditer(code):
        word = match.group(0)
        if word in names and word not in first:
            first[word] = code.count("\n", 0, match.start()) + 1
    return tuple(first.items())


@per_file
def boot_uses(text: str) -> tuple[tuple[str, int], ...]:
    code = code_only(text)
    return tuple((match.group(1), code.count("\n", 0, match.start()) + 1)
                 for match in USE_BOOT.finditer(code))


@per_file
def tree_wording(text: str) -> tuple[tuple[str, int], ...]:
    """Each string literal that names the Device Tree, with its line."""
    code = code_only(text)
    return tuple((match.group(0), code.count("\n", 0, match.start()) + 1)
                 for match in LITERAL.finditer(code)
                 if match.group(0).startswith('"')
                 and not match.group(0).startswith('"kernel/')
                 and TREE_WORDING.search(match.group(0)))


def check(root: Path) -> int:
    reader = root / READER
    if not reader.is_file():
        print(f"FAIL fdt-platform-only: {READER} is not there, so this check "
              "would refuse nothing. Point READER at the Device Tree reader.")
        return 1
    names = declared(reader.read_text(encoding="ascii"))
    checked = 0
    failures: list[str] = []
    for path in kernel_tree(root):
        relative = path.relative_to(root).as_posix()
        if relative.startswith(PLATFORM_SIDE):
            continue
        checked += 1
        text = path.read_text(encoding="ascii")
        failures.extend(f'{relative}:{line}: use "{used}"'
                        for used, line in boot_uses(text))
        failures.extend(f"{relative}:{line}: {name}"
                        for name, line in named(text, names))
        failures.extend(f"{relative}:{line}: {literal}"
                        for literal, line in tree_wording(text))
    if failures:
        print("FAIL fdt-platform-only:")
        for failure in failures:
            print(f"  {failure}")
        print("Neutral code takes the boot facts of kernel/lib/boot_facts.tkb; "
              "the platform reads the Device Tree and fills them "
              "(kernel/platform/fdt_boot.tkb, GitHub issue #2692). What it "
              "prints names no firmware; the platform passes its source's "
              "name (platform_boot_source, #2732).")
        return 1
    report_pass("fdt-platform-only",
                f"{checked} neutral kernel files use no file of kernel/boot, "
                f"name none of the {len(names)} declarations of {READER} and "
                "print no Device Tree wording",
                files=checked, names=len(names))
    return 0


def main() -> int:
    return check(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT)


if __name__ == "__main__":
    raise SystemExit(main())
