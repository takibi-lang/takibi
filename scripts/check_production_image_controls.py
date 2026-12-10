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


def depfile_problems(sources: list[str], absolute: bool = False,
                     allowed=None) -> list[str]:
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
    return check.problems(compiled, TABLE,
                          check.COUNTER_HOOKS if allowed is None else allowed)


def expect(found: list[str], needle: str, case: str) -> None:
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a refusal naming {needle!r}, got {found}")


def main() -> int:
    if TABLE_PROBLEMS:
        raise SystemExit(f"scripts/trust_class.tsv refused: {TABLE_PROBLEMS}")
    hooks = sorted(check.COUNTER_HOOKS)
    clean = [PRODUCTION] + hooks
    found = depfile_problems(clean)
    if found:
        raise SystemExit(f"production sources and the counter hooks: refused {found}")
    found = depfile_problems(clean, absolute=True)
    if found:
        raise SystemExit(f"absolute depfile paths: refused {found}")
    # A test root's files are refused by name.
    for name in ("kernel/init/test_driver.tkb", "kernel/init/contention_probes.tkb",
                 "kernel/init/ext2_fixture.tkb", "kernel/platform/qemu/init.tkb"):
        expect(depfile_problems(clean + [name]), name, f"{name} in the image")
    expect(depfile_problems(clean + ["kernel/tests/ext2/httpd_elf_shapes.tkb"]),
           "a kernel/tests file", "a kernel/tests file in the image")
    # A counter hook the image stopped linking is stale.
    expect(depfile_problems([PRODUCTION] + hooks[1:]), hooks[0],
           "a listed counter hook the image no longer links")
    # A listed name that is not a test row is refused.
    expect(depfile_problems(clean + [PRODUCTION],
                            allowed={**check.COUNTER_HOOKS, PRODUCTION: "x"}),
           "not a test row", "a production file listed as a counter hook")
    report_pass("production-image controls",
                "test-root files and kernel/tests files are refused by name, a "
                "stale or mislabelled counter hook is refused, the real list passes",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
