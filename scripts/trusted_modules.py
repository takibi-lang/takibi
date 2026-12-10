#!/usr/bin/env python3
"""The trusted modules of the maintained kernel (GitHub issue #1622).

scripts/trusted_modules.tsv lists every kernel .tkb file that may hold an
`unsafe { }` block, a raw pointer cast (`as *T`) or an extern declaration,
with the number of each it holds and why. Everything else is refused: a
file outside the list that gains one of the three fails, so a new trusted
site is a decision made in the table with a reason (the #989 mint-list
approach, applied to whole files). The counts are a ratchet in each
category: a file over its row or UNDER its row fails, so a count only falls
by an edit made on purpose, and `--lower` writes the lower counts in the
same commit. Since the rows cover every file, the totals that
scripts/measure_trusted_base.py reports can only fall too.

The counts are the inventory's own (measure_trusted_base.unsafe_blocks,
classify_raw_pointer_casts and EXTERN_PATTERN), taken over every kernel
.tkb outside kernel/build, whatever its trust class (#1621): production,
kernel-test and el0-test files are all listed and all ratcheted. The scan
is lexical and needs no build, so it runs in the fast gate.
"""

import re
import sys
from pathlib import Path

import measure_trusted_base as inventory

REPO_ROOT = inventory.REPO_ROOT
TABLE = Path(__file__).resolve().parent / "trusted_modules.tsv"
CATEGORIES = ("unsafe", "casts", "externs")
EXTERN_RE = re.compile(inventory.EXTERN_PATTERN)
CAST_RE = re.compile(r"\bas\s+\*")


def kernel_sources(root: Path = REPO_ROOT) -> list[str]:
    kernel = root / "kernel"
    build = kernel / "build"
    return sorted(path.relative_to(root).as_posix()
                  for path in kernel.rglob("*.tkb")
                  if build not in path.parents)


def counts(path: Path) -> tuple[int, int, int]:
    text = path.read_text()
    unsafe = len(inventory.unsafe_blocks(path)) if "unsafe" in text else 0
    return (unsafe, len(CAST_RE.findall(text)), len(EXTERN_RE.findall(text)))


def measure(root: Path = REPO_ROOT) -> dict[str, tuple[int, int, int]]:
    """file -> counts, for every kernel source with any nonzero count."""
    result = {}
    for name in kernel_sources(root):
        found = counts(root / name)
        if any(found):
            result[name] = found
    return result


def read_table(path: Path = TABLE) -> tuple[dict[str, tuple[tuple[int, int, int], str]], list[str]]:
    rows: dict[str, tuple[tuple[int, int, int], str]] = {}
    problems = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if (len(fields) != 5 or not fields[4].strip()
                or not all(f.isdigit() for f in fields[1:4])):
            problems.append(f"{path.name}:{number}: a row is file, unsafe, "
                            "casts, externs and a reason, tab separated")
            continue
        if fields[0] in rows:
            problems.append(f"{path.name}:{number}: {fields[0]} appears twice")
            continue
        rows[fields[0]] = ((int(fields[1]), int(fields[2]), int(fields[3])),
                           fields[4])
    return rows, problems


def problems(found: dict[str, tuple[int, int, int]],
             rows: dict[str, tuple[tuple[int, int, int], str]]) -> list[str]:
    result = []
    for name in sorted(found):
        if name not in rows:
            have = ", ".join(f"{n} {c}" for n, c in zip(found[name], CATEGORIES) if n)
            result.append(
                f"{name}: {have} and no row in scripts/trusted_modules.tsv; "
                "unsafe blocks, raw pointer casts and externs stay in the "
                "listed trusted modules -- move the site into one, or add "
                "the file with its reason")
    for name, (want, _) in sorted(rows.items()):
        if want == (0, 0, 0):
            result.append(f"{name}: a row of zero; delete the row")
            continue
        have = found.get(name, (0, 0, 0))
        if name not in found and not (REPO_ROOT / name).exists():
            result.append(f"{name}: has a row and no longer exists; delete the row")
            continue
        for category, h, w in zip(CATEGORIES, have, want):
            if h > w:
                result.append(
                    f"{name}: {h} {category}, over its row of {w}; a new "
                    "trusted site is a decision, made in the row with a reason")
            elif h < w:
                result.append(
                    f"{name}: {h} {category}, under its row of {w}; lower the "
                    "row in this commit (`--lower` does it) so the count "
                    "cannot climb back unnoticed")
    return result


def lower(path: Path, found: dict[str, tuple[int, int, int]]) -> list[str]:
    """Lower every row to what its file now has; never raise, never add."""
    changed, out = [], []
    for line in path.read_text().splitlines():
        fields = line.split("\t")
        if line.startswith("#") or len(fields) != 5:
            out.append(line)
            continue
        want = tuple(int(f) for f in fields[1:4])
        have = found.get(fields[0], (0, 0, 0))
        new = tuple(min(h, w) for h, w in zip(have, want))
        if new != want:
            changed.append(f"{fields[0]}: {'/'.join(map(str, want))} -> "
                           f"{'/'.join(map(str, new))}")
        if any(new):
            out.append("\t".join([fields[0], *map(str, new), fields[4]]))
    path.write_text("\n".join(out) + "\n")
    return changed
