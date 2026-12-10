#!/usr/bin/env python3
"""Controls for scripts/buildcheck_production_image.py (GitHub issue #1630).

Each case plants one depfile shape and expects the check's verdict, so a rule
that stops firing fails here, in the fast gate, rather than letting a test
root's file into a production image unnoticed. The real table is used, and
the planted depfiles name real files.
"""

import tempfile
from pathlib import Path

import buildcheck_production_image as check
import trust_class
from pass_line import CaseCount, report_pass

CASES = CaseCount()
TABLE, TABLE_PROBLEMS = trust_class.read_table()
PRODUCTION = "kernel/kernel/syscall.tkb"
# Production rows named like test machinery (scripts/trust_class.tsv): a
# production image links them, so they must pass.
PRODUCTION_ROWS = ["kernel/kernel/process_test_evidence.tkb",
                   "kernel/kernel/syscall_test_evidence.tkb",
                   "kernel/kernel/test_driver_phase.tkb",
                   "kernel/kernel/stall_probe.tkb",
                   "kernel/kernel/workload_evidence.tkb"]


def depfile_problems(sources: list[str], absolute: bool = False) -> list[str]:
    CASES.note()
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "deps.d"
        names = [str(check.ROOT / name) if absolute else name for name in sources]
        path.write_text("main-production.o: " + " \\\n  ".join(names) +
                        "\nmain-production.o: kernel/EXECUTION_MODEL\n",
                        encoding="ascii")
        compiled = check.compiled(path)
    if compiled != set(sources):
        raise SystemExit(f"depfile read {sorted(compiled)}, planted {sorted(sources)}")
    return check.problems(compiled, TABLE)


def expect(found: list[str], needle: str, case: str) -> None:
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a refusal naming {needle!r}, got {found}")


def main() -> int:
    if TABLE_PROBLEMS:
        raise SystemExit(f"scripts/trust_class.tsv refused: {TABLE_PROBLEMS}")
    clean = [PRODUCTION] + PRODUCTION_ROWS
    found = depfile_problems(clean)
    if found:
        raise SystemExit(f"production sources: refused {found}")
    found = depfile_problems(clean, absolute=True)
    if found:
        raise SystemExit(f"absolute depfile paths: refused {found}")
    # A test root's files are refused by name.
    for name in ("kernel/init/test_driver.tkb", "kernel/init/contention_probes.tkb",
                 "kernel/init/ext2_fixture.tkb", "kernel/platform/qemu/init.tkb"):
        expect(depfile_problems(clean + [name]), name, f"{name} in the image")
    expect(depfile_problems(clean + ["kernel/tests/ext2/httpd_elf_shapes.tkb"]),
           "a kernel/tests file", "a kernel/tests file in the image")
    # A kernel-test file a production file once reached directly (GitHub
    # issue #1629's counter hooks) is refused like any other.
    for name in ("kernel/kernel/syscall_test_lifecycle.tkb",
                 "kernel/kernel/log_storm_evidence.tkb"):
        expect(depfile_problems(clean + [name]), name, f"{name} in the image")
    report_pass("production-image controls",
                "test-root and kernel-test files and kernel/tests files are "
                "refused by name, production rows named like tests pass",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
