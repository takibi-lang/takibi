#!/usr/bin/env python3
"""Ratchet on the text a test kernel links and its production image does not.

GitHub issue #1801 (slice S0): the test kernel (kernel.elf) carries in-kernel
probes, fixtures and evidence readers that the production image
(kernel-production.elf) leaves out. Each platform's difference is measured
as the defined, sized text symbols (nm type t/T) present in the test image
and absent from the production image: how many, and their total bytes.

scripts/test_production_delta.tsv holds one ceiling per platform. The
measurement fails above either ceiling: a change that adds test-only kernel
text either moves that test to an EL0 program on the test disk (#1801's
class (a)) or raises the ceiling in the same commit with a reason naming the
issue that needs the in-kernel probe (class (b)). A measurement more than
SLACK below a ceiling also fails, asking for the ceiling to be lowered, so
the room a move frees is not silently spent later. The slack absorbs code
generation noise from compiler changes that touch both images alike.

With --report the check also prints the test-only bytes per source file,
attributed through the compiled call graph (main.o.facts/callgraph.tsv), so
a failing measurement names its owners.

Usage: buildcheck_test_production_delta.py PLATFORM TEST_ELF PRODUCTION_ELF
           [--callgraph TSV] [--report] [--table TSV]
"""

import argparse
import subprocess
import sys
from collections import Counter
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
TABLE = ROOT / "scripts" / "test_production_delta.tsv"
HEADER = ["platform", "symbols", "bytes", "reason"]
SLACK_SYMBOLS = 16
SLACK_BYTES = 4096
NM = "llvm-nm-20"


def text_symbols(nm_output: str) -> dict[str, int]:
    """Sized text symbols from `nm --defined-only -S` output: name -> size."""
    result = {}
    for line in nm_output.splitlines():
        words = line.split()
        if len(words) != 4 or words[2] not in ("t", "T"):
            continue
        result[words[3]] = int(words[1], 16)
    return result


def read_symbols(elf: Path) -> dict[str, int]:
    out = subprocess.run([NM, "--defined-only", "-S", str(elf)],
                         check=True, capture_output=True, text=True).stdout
    return text_symbols(out)


def delta(test: dict[str, int], production: dict[str, int]) -> dict[str, int]:
    return {name: size for name, size in test.items() if name not in production}


def read_table(path: Path) -> tuple[dict[str, tuple[int, int]], list[str]]:
    rows, problems = {}, []
    lines = path.read_text(encoding="ascii").splitlines()
    body = [line for line in lines if line and not line.startswith("#")]
    if not body or body[0].split("\t") != HEADER:
        return {}, [f"{path.name}: header must be {HEADER}"]
    for line in body[1:]:
        cells = line.split("\t")
        if len(cells) != len(HEADER):
            problems.append(f"{path.name}: {line!r} has {len(cells)} cells")
            continue
        platform, symbols, size, reason = cells
        if platform in rows:
            problems.append(f"{path.name}: {platform} listed twice")
        if not symbols.isdigit() or not size.isdigit():
            problems.append(f"{path.name}: {platform}: ceilings must be integers")
            continue
        if "#" not in reason:
            problems.append(f"{path.name}: {platform}: the reason names no issue")
        rows[platform] = (int(symbols), int(size))
    return rows, problems


def verdict(platform: str, measured: tuple[int, int],
            ceiling: tuple[int, int]) -> list[str]:
    problems = []
    for what, got, limit, slack in (("symbols", measured[0], ceiling[0], SLACK_SYMBOLS),
                                    ("bytes", measured[1], ceiling[1], SLACK_BYTES)):
        if got > limit:
            problems.append(
                f"{platform}: {got} test-only text {what} exceed the ceiling "
                f"{limit}; move the test to an EL0 program on the test disk, "
                "or raise the ceiling with a reason naming the issue")
        elif got < limit - slack:
            problems.append(
                f"{platform}: {got} test-only text {what} are more than {slack} "
                f"below the ceiling {limit}; lower the ceiling to {got} in "
                "scripts/test_production_delta.tsv")
    return problems


def owners(only: dict[str, int], callgraph: Path) -> Counter:
    files = {}
    for line in callgraph.read_text(encoding="utf-8").splitlines():
        cells = line.split("\t")
        if len(cells) > 3 and not line.startswith(("#", "file\t")):
            files.setdefault(cells[3], cells[0])
    result = Counter()
    for name, size in only.items():
        result[files.get(name, "(unmapped)")] += size
    return result


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.add_argument("platform")
    parser.add_argument("test_elf", type=Path)
    parser.add_argument("production_elf", type=Path)
    parser.add_argument("--callgraph", type=Path)
    parser.add_argument("--report", action="store_true")
    parser.add_argument("--table", type=Path, default=TABLE)
    args = parser.parse_args(argv[1:])
    table, problems = read_table(args.table)
    if args.platform not in table:
        problems.append(f"{args.table.name}: no ceiling for {args.platform}")
    test = read_symbols(args.test_elf)
    production = read_symbols(args.production_elf)
    only = delta(test, production)
    measured = (len(only), sum(only.values()))
    if args.platform in table:
        problems += verdict(args.platform, measured, table[args.platform])
    if args.report or problems:
        print(f"test-production-delta {args.platform}: {measured[0]} symbols, "
              f"{measured[1]} bytes")
        if args.callgraph is not None:
            for name, size in owners(only, args.callgraph).most_common(40):
                print(f"  {size:8d}  {name}")
    for problem in problems:
        print(f"ERROR test-production-delta: {problem}")
    if problems:
        print(f"FAIL test-production-delta: {len(problems)} problem(s)")
        return 1
    report_pass("test-production-delta",
                f"{args.platform} test-only text {measured[0]} symbols, "
                f"{measured[1]} bytes, within the ceiling",
                test_symbols=len(test), production_symbols=len(production))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
