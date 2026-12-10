#!/usr/bin/env python3
"""GitHub issue #1560: arch-neutral code keeps a counter value 64 bits wide.

The system counter is 64 bits on AArch64 (CNTPCT_EL0) and on RISC-V (mtime),
while a usize is 32 bits on RV32, where a 10 MHz tick count passes 2^32
after 429 s. kernel/arch/@/kernel/timer.tkb therefore answers a tick as a
u64 (counter_read, counter_read_ordered, counter_frequency), and a deadline
or timestamp is compared as a u64. Converting a counter read straight to a
usize, `read_cntpct() as usize` or `counter_read() as usize`, is the shape
this refuses; a usize may still hold a difference the caller has bounded,
which is spelled `(counter_read() - start) as usize` and is not matched.

GitHub issue #1646 adds two shapes. The AArch64 names read_cntpct and
read_cntfrq (i64) stay inside kernel/arch/: arch-neutral code calls the u64
API, which a RISC-V arch tree supplies without AArch64-named functions. And
a local bound to a bare counter read (`let now: u64 = counter_read();`, or a
later `now = counter_read();`) and then cast below 64 bits in the same
function (`now as usize`) is the same narrowing spelled through a variable,
the shape #1560 fixed by hand in tcp_retx_pass_due. A local bound to a
difference (`let spent: u64 = counter_read() - start;`) is a bounded value
and is not tracked. The variable rule is textual and function-local: a read
stored in a struct field or passed through a call is not followed.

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
from source_scan import code_only, function_header, per_file

CHECKOUT = Path(__file__).resolve().parent.parent
SCAN_TREES = ("kernel", "linux_user")
ARCH_TREE = "kernel/arch/"
COUNTER_READS = r"(?:read_cntpct|read_cntfrq|counter_read|counter_read_ordered|counter_frequency)"
NARROW_TYPES = r"(?:usize|u32|i32)\b"
NARROWED = re.compile(r"\b" + COUNTER_READS + r"\(\)\s*as\s+" + NARROW_TYPES)
# GitHub issue #1646: the AArch64 names, refused outside kernel/arch/.
AARCH64_NAMES = re.compile(r"\b(?:read_cntpct|read_cntfrq)\s*\(")
# A local whose whole value is one counter read: a `let` binding or a plain
# assignment, the read alone up to the semicolon.
BOUND = re.compile(r"(?:\blet\s+(?:mut\s+)?)?\b([A-Za-z_]\w*)\s*(?::\s*\w+\s*)?=\s*"
                   + COUNTER_READS + r"\(\)\s*;")
HEADER = function_header()
READ = re.compile(r"\b" + COUNTER_READS + r"\(\)")


@per_file
def scan(relative: str, text: str) -> tuple[int, tuple[str, ...]]:
    reads = 0
    found = []
    bound: dict[str, int] = {}
    for number, code in enumerate(code_only(text).splitlines(), start=1):
        # Cheap substring tests first: most lines hold none of these.
        if bound and "fn" in code and HEADER.match(code):
            bound = {}
        if bound and " as " in code:
            for name, line in bound.items():
                for match in re.finditer(r"\b" + re.escape(name) + r"\s+as\s+"
                                         + NARROW_TYPES, code):
                    found.append(f"{relative}:{number}: {match.group(0)} "
                                 f"(a counter read, bound on line {line})")
        if "read_cnt" in code:
            for match in AARCH64_NAMES.finditer(code):
                found.append(f"{relative}:{number}: {match.group(0)}) outside kernel/arch")
        if "read_cnt" not in code and "counter_" not in code:
            continue
        reads += len(READ.findall(code))
        for match in NARROWED.finditer(code):
            found.append(f"{relative}:{number}: {match.group(0)}")
        for match in BOUND.finditer(code):
            bound[match.group(1)] = number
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
        print("Keep a counter value a u64 (GitHub issues #1560, #1646): read it "
              "with counter_read()/counter_frequency(), not the AArch64 "
              "read_cntpct()/read_cntfrq(), and narrow only a bounded "
              "difference.")
        return 1
    report_pass("tick-width",
                f"{checked} arch-neutral files narrow no counter read below 64 bits, "
                f"directly or through a local, and call no AArch64 counter name "
                f"({reads} counter reads)",
                files=checked, reads=reads)
    return 0


def main() -> int:
    return check(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT)


if __name__ == "__main__":
    raise SystemExit(main())
