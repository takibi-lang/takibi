#!/usr/bin/env python3
"""A production image links no kernel-test file but the counter hooks' targets.

GitHub issue #1630 (maintainer decision D43 (C)): each platform has a
production root, kernel/platform/<platform>/production.tkb, which boots
without the self-test driver, the boot probes and the ext2 fixture. Every
land builds it, and this check reads the depfile the build just wrote: the
compiled `use` closure, which is every file the program's names can resolve
to. A file that scripts/trust_class.tsv classes as test (kernel-test,
#1621) may appear there only if COUNTER_HOOKS below names it. Those are the
production paths that still call kernel-test files directly -- the counter
hooks GitHub issue #1629 inverts -- and the list only shrinks: a listed file
the production image no longer links is refused, so the entry is deleted in
the change that stops linking it.

The check is the depfile's, not a boot: no lane runs a production image on
every land (D43). It does not decide that the image works, only that the
test machinery left it.

Usage: buildcheck_production_image.py DEPFILE
"""

import sys
from pathlib import Path

import trust_class
from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent

# Kernel-test files a production image may still link, each with the
# production file that reaches it. GitHub issue #1629 removes them.
COUNTER_HOOKS = {
    "kernel/arch/arm64/kernel/fpsimd_probe_extern.tkb":
        "exception_frame.tkb: the IRQ path reports to the FP/SIMD fixture",
    "kernel/kernel/console_contention_evidence.tkb":
        "exception_evidence.tkb and workload_evidence.tkb read probe state",
    "kernel/kernel/log_storm_evidence.tkb":
        "syscall.tkb: the log syscall path feeds the log-storm probe",
    "kernel/kernel/process_test_evidence.tkb":
        "process.tkb: process paths bump evidence counters",
    "kernel/kernel/stall_probe.tkb":
        "process.tkb, secondary.tkb, workload_evidence.tkb: stall probe points",
    "kernel/kernel/syscall_test_evidence.tkb":
        "syscall.tkb: syscall paths bump evidence counters",
    "kernel/kernel/syscall_test_lifecycle.tkb":
        "syscall.tkb, exec.tkb: test-driver-orchestrated syscall fields",
    "kernel/kernel/test_driver_phase.tkb":
        "process.tkb, memory.tkb, ext2.tkb, production.tkb: the phase token",
}


def compiled(depfile: Path) -> set[str]:
    """The `.tkb` sources on the depfile's first rule line, repo-relative."""
    first = depfile.read_text().replace("\\\n", " ").split("\n", 1)[0]
    _, _, prerequisites = first.partition(":")
    result = set()
    for word in prerequisites.split():
        path = Path(word)
        if path.is_absolute():
            try:
                path = path.relative_to(ROOT)
            except ValueError:
                continue
        text = path.as_posix()
        if text.startswith("kernel/") and text.endswith(".tkb"):
            result.add(text)
    return result


def problems(sources: set[str], table: trust_class.Table,
             allowed: dict[str, str] = COUNTER_HOOKS) -> list[str]:
    found = []
    for name in sorted(sources):
        if name.startswith(trust_class.TEST_TREE):
            found.append(f"{name}: a kernel/tests file in a production image")
        elif name in table.test and name not in allowed:
            found.append(f"{name}: a kernel-test file (scripts/trust_class.tsv) "
                         "in a production image; reach it from a test root only")
    for name in sorted(allowed):
        if name not in sources:
            found.append(f"{name}: listed in COUNTER_HOOKS but the production "
                         "image no longer links it; delete the entry")
        elif name not in table.test:
            found.append(f"{name}: listed in COUNTER_HOOKS but not a test row")
    return found


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    depfile = Path(argv[1])
    if not depfile.exists():
        print(f"FAIL production-image: {depfile} does not exist", file=sys.stderr)
        return 1
    table, table_errors = trust_class.read_table()
    sources = compiled(depfile)
    errors = table_errors + problems(sources, table)
    if not sources:
        errors.append(f"{depfile}: names no kernel source")
    for error in errors:
        print(f"ERROR production-image: {error}")
    if errors:
        print(f"FAIL production-image: {len(errors)} problem(s)")
        return 1
    report_pass("production-image",
                "the production image links no kernel-test file but the counter hooks",
                sources=len(sources), counter_hooks=len(COUNTER_HOOKS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
