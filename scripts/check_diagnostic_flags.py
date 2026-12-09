#!/usr/bin/env python3
"""Every --flag a compiler string names exists in the CLI table.

GitHub issue #1572: Llvm_gen's riscv32 atomics error told users to pass
"+a in --features" while no --features flag existed (#1553 added it). The
flag table in bin/main.ml is the authority and CLI.md is its generated copy
(cli-flags-control keeps them equal), so this reads CLI.md and every OCaml
string literal in lib/ and bin/, comments excluded, and refuses a --flag
spelling the table does not define.

Strength: every string literal is checked, whether or not it reaches a
diagnostic, so a flag of another tool needs an entry in FOREIGN with its
reason. A flag spelled across concatenated literals is not seen.
"""

from __future__ import annotations

import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE_DIRS = ("lib", "bin")

# Flags of other tools that compiler strings legitimately name.
FOREIGN = {
    "--gc-sections": "ld.lld's flag, named by --no-function-sections' help",
}

TABLE_ROW = re.compile(r"^\| `(--?[A-Za-z0-9][A-Za-z0-9-]*)` \|", re.M)
FLAG = re.compile(r"(?<![\w-])--[A-Za-z][A-Za-z0-9-]*")
CHAR_LITERAL = re.compile(r"'(?:\\(?:[0-9]{3}|x[0-9a-fA-F]{2}|.)|[^\\'\n])'")
QUOTED_OPEN = re.compile(r"\{([a-z_]*)\|")


def string_literals(src: str):
    """Yield (line, text) for each "..." and {|...|} literal outside
    comments. OCaml comments nest and may contain string literals."""
    i, n, depth, line = 0, len(src), 0, 1
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
        elif src.startswith("(*", i):
            depth += 1
            i += 2
        elif depth and src.startswith("*)", i):
            depth -= 1
            i += 2
        elif c == '"':
            start_line, j, buf = line, i + 1, []
            while j < n and src[j] != '"':
                if src[j] == "\\":
                    buf.append(src[j:j + 2])
                    j += 2
                    continue
                if src[j] == "\n":
                    line += 1
                buf.append(src[j])
                j += 1
            if not depth:
                yield start_line, "".join(buf)
            i = j + 1
        elif c == "'" and CHAR_LITERAL.match(src, i):
            i = CHAR_LITERAL.match(src, i).end()
        elif c == "{" and QUOTED_OPEN.match(src, i):
            m = QUOTED_OPEN.match(src, i)
            close = "|" + m.group(1) + "}"
            j = src.find(close, m.end())
            j = n if j < 0 else j
            body = src[m.end():j]
            if not depth:
                yield line, body
            line += body.count("\n")
            i = j + len(close)
        else:
            i += 1


def main() -> int:
    cli = ROOT / "CLI.md"
    table = set(TABLE_ROW.findall(cli.read_text()))
    if not table:
        print(f"FAIL diagnostic-flags: no flag rows in {cli}", file=sys.stderr)
        return 1
    files = sorted(p for d in SOURCE_DIRS for p in (ROOT / d).rglob("*.ml")
                   if "_build" not in p.parts)
    problems, named = [], 0
    for path in files:
        for line, text in string_literals(path.read_text()):
            for flag in FLAG.findall(text):
                named += 1
                if flag not in table and flag not in FOREIGN:
                    problems.append(f"{path.relative_to(ROOT)}:{line}: names "
                                    f"{flag}, which is not in the CLI table")
    for flag in sorted(set(FOREIGN) & table):
        problems.append(f"FOREIGN lists {flag}, which is now a compiler flag")
    if problems:
        for p in problems:
            print(f"FAIL diagnostic-flags: {p}", file=sys.stderr)
        return 1
    report_pass("diagnostic-flags",
                f"{named} --flag spellings in {len(files)} lib/ and bin/ files "
                f"name one of {len(table)} CLI flags or a listed foreign flag",
                files=len(files), spellings=named, flags=len(table))
    return 0


if __name__ == "__main__":
    sys.exit(main())
