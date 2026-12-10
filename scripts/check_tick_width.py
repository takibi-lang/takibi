#!/usr/bin/env python3
"""GitHub issue #1560: arch-neutral code keeps a counter value 64 bits wide.

The system counter is 64 bits on AArch64 (CNTPCT_EL0) and on RISC-V (mtime),
while a usize is 32 bits on RV32, where a 10 MHz tick count passes 2^32
after 429 s. kernel/arch/@/kernel/timer.tkb therefore answers a tick as a
u64 (counter_read, counter_read_ordered, counter_frequency), and a deadline
or timestamp is compared as a u64. Converting a counter read straight to a
usize, `read_cntpct() as usize` or `counter_read() as usize`, is the shape
this refuses; a usize may still hold a difference the caller has bounded,
which is spelled `(read_cntpct() - start) as usize` and is not matched.

Scanned: every tracked-tree `.tkb` under kernel/ and linux_user/ outside
kernel/arch/, where a usize has the architecture's known width. Comments
are not code.

Usage: check_tick_width.py [ROOT]   (default: the checkout)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, per_file

CHECKOUT = Path(__file__).resolve().parent.parent
SCAN_TREES = ("kernel", "linux_user")
ARCH_TREE = "kernel/arch/"
COUNTER_READS = r"(?:read_cntpct|read_cntfrq|counter_read|counter_read_ordered|counter_frequency)"
NARROWED = re.compile(r"\b" + COUNTER_READS + r"\(\)\s*as\s+(?:usize|u32|i32)\b")


@per_file
def scan(relative: str, text: str) -> tuple[int, tuple[str, ...]]:
    reads = 0
    found = []
    for number, code in enumerate(code_only(text).splitlines(), start=1):
        reads += len(re.findall(r"\b" + COUNTER_READS + r"\(\)", code))
        for match in NARROWED.finditer(code):
            found.append(f"{relative}:{number}: {match.group(0)}")
    return reads, tuple(found)


def check(root: Path) -> int:
    checked = 0
    reads = 0
    failures: list[str] = []
    for tree in SCAN_TREES:
        for path in sorted((root / tree).rglob("*.tkb")):
            relative = path.relative_to(root).as_posix()
            if relative.startswith(ARCH_TREE):
                continue
            checked += 1
            count, found = scan(relative, path.read_text(encoding="ascii"))
            reads += count
            failures.extend(found)
    if failures:
        print("FAIL tick-width:")
        for failure in failures:
            print(f"  {failure}")
        print("Keep a counter value a u64 (GitHub issue #1560): read it with "
              "counter_read()/counter_frequency() and narrow only a bounded "
              "difference.")
        return 1
    report_pass("tick-width",
                f"{checked} arch-neutral files narrow no counter read below 64 bits "
                f"({reads} counter reads)",
                files=checked, reads=reads)
    return 0


def main() -> int:
    return check(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT)


if __name__ == "__main__":
    raise SystemExit(main())
