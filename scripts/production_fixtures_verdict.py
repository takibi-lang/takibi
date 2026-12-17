#!/usr/bin/env python3
"""Verdict on the EL0 fixture runner's UART output (GitHub issue #1801 S1).

kernel/tests/ext2/fixtures.sh runs on the production fixture disk inside
kernelcheck-dma-qemu's production boot. The boot itself stops at the first
ash prompt, which BusyBox init starts only after the runner's sysinit step
has exited. This reads the transcript and fails unless every fixture the
runner names reported ok, none reported FAILED, and the end line's count
matches. A fixture that never ran, a runner killed half way, and a boot
that reached the prompt without running the runner all fail here.

Usage: production_fixtures_verdict.py TRANSCRIPT [RUNNER]
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / "kernel" / "tests" / "ext2" / "fixtures.sh"
PLANTED = "planted-failure"
RESULT = re.compile(r"fixture ([a-z0-9-]+): (ok|FAILED)\s*$")
END = re.compile(r"fixtures: end (\d+) ok( (\d+) failed)?\s*$")


def expected(runner_text: str) -> list[str]:
    names = re.findall(r"^\s*report ([a-z0-9-]+) ", runner_text, re.MULTILINE)
    return [name for name in names if name != PLANTED]


def problems(transcript: str, names: list[str]) -> list[str]:
    found = []
    results: dict[str, str] = {}
    end = None
    for line in transcript.splitlines():
        line = line.replace("\r", "")
        match = RESULT.search(line)
        if match:
            if match.group(1) in results:
                found.append(f"fixture {match.group(1)} reported twice")
            results[match.group(1)] = match.group(2)
            continue
        match = END.search(line)
        if match:
            end = match
    if not names:
        found.append("the runner names no fixture")
    for name in names:
        if name not in results:
            found.append(f"fixture {name} did not report")
    for name, verdict in results.items():
        if verdict != "ok":
            found.append(f"fixture {name} FAILED")
        elif name not in names:
            found.append(f"fixture {name} is not one the runner names")
    if end is None:
        found.append("no 'fixtures: end' line: the runner did not finish")
    else:
        passed = sum(1 for verdict in results.values() if verdict == "ok")
        if int(end.group(1)) != passed or end.group(2):
            found.append(f"end line {end.group(0).strip()!r} disagrees with "
                         f"{passed} ok result line(s)")
    return found


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3):
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    transcript = Path(argv[1]).read_text(encoding="utf-8", errors="replace")
    runner = Path(argv[2]) if len(argv) == 3 else RUNNER
    names = expected(runner.read_text(encoding="ascii"))
    found = problems(transcript, names)
    for problem in found:
        print(f"ERROR production-fixtures: {problem}")
    if found:
        print(f"FAIL production-fixtures: {len(found)} problem(s) in {argv[1]}")
        return 1
    print(f"PASS production-fixtures: {len(names)} EL0 fixture(s) ok on the "
          "production image")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
