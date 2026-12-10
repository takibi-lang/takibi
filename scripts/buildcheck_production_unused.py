#!/usr/bin/env python3
"""The production roots' unused functions only fall.

GitHub issue #1638: the production images (kernel/platform/<platform>/
production.tkb, #1630) compile with --internal-allow-unused, because
production files still hold functions only the test root calls. The
compiler lists what its unused check would have rejected in the facts file
unused.tsv (file, name). This check holds that list to
scripts/production_unused.tsv, one row per platform and file with the
count the file had when its row was last lowered:

- a file whose count rose, or a file with no row, is refused: a new
  test-only function belongs in a kernel-test file (scripts/trust_class.tsv);
- a file whose count fell is refused until its row is lowered to match
  (`--lower PLATFORM UNUSED_TSV`), so the ceiling can only fall.

When every row is gone, drop --internal-allow-unused from the production
rules in the Makefile and this check with it.

Usage: buildcheck_production_unused.py PLATFORM UNUSED_TSV
       buildcheck_production_unused.py --lower PLATFORM UNUSED_TSV
"""

import sys
from collections import Counter
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
TABLE = ROOT / "scripts" / "production_unused.tsv"
PLATFORMS = ("qemu", "rpi5")


def measure(unused: Path) -> Counter:
    found = Counter()
    for line in unused.read_text().splitlines():
        if line:
            found[line.split("\t")[0]] += 1
    return found


def read_rows(table: Path, platform: str) -> dict[str, int]:
    rows = {}
    for line in table.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 3 or fields[0] not in PLATFORMS:
            raise SystemExit(f"FAIL production-unused: malformed row {line!r}")
        if fields[0] == platform:
            rows[fields[1]] = int(fields[2])
    return rows


def problems(found: Counter, rows: dict[str, int], platform: str) -> list[str]:
    out = []
    for path in sorted(set(found) | set(rows)):
        have, want = found.get(path, 0), rows.get(path, 0)
        if have > want:
            out.append(f"{platform} {path}: {have} unused function(s) against "
                       f"the row's {want}; move test-only functions to a "
                       "kernel-test file (#1638)")
        elif have < want:
            out.append(f"{platform} {path}: {have} unused function(s), below "
                       f"the row's {want}; lower it with --lower {platform}")
    return out


def lower(table: Path, platform: str, found: Counter) -> list[str]:
    changed, out = [], []
    for line in table.read_text().splitlines():
        fields = line.split("\t")
        if line.startswith("#") or len(fields) != 3 or fields[0] != platform:
            out.append(line)
            continue
        want, have = int(fields[2]), found.get(fields[1], 0)
        new = min(want, have)
        if new != want:
            changed.append(f"{platform} {fields[1]}: {want} -> {new}")
        if new:
            out.append("\t".join([platform, fields[1], str(new)]))
    table.write_text("\n".join(out) + "\n")
    return changed


def main(args: list[str], table: Path = TABLE) -> int:
    if len(args) == 3 and args[0] == "--lower" and args[1] in PLATFORMS:
        for line in lower(table, args[1], measure(Path(args[2]))):
            print(f"lowered {line}")
        return 0
    if len(args) != 2 or args[0] not in PLATFORMS:
        sys.exit(__doc__.split("Usage: ")[1])
    platform = args[0]
    found = measure(Path(args[1]))
    rows = read_rows(table, platform)
    bad = problems(found, rows, platform)
    for problem in bad:
        print(f"ERROR production-unused: {problem}")
    if bad:
        print(f"FAIL production-unused: {len(bad)} problem(s) against "
              "scripts/production_unused.tsv")
        return 1
    report_pass(
        "production-unused",
        f"{platform}: {sum(found.values())} unused function(s) in "
        f"{len(found)} production file(s), each equal to its row "
        "(the ceiling only falls, #1638)",
        rows=len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
