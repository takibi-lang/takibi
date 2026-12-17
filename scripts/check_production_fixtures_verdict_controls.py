#!/usr/bin/env python3
"""Controls for scripts/production_fixtures_verdict.py (GitHub issue #1801).

Planted transcripts against the real runner's fixture list: a clean run
passes; a FAILED fixture, a missing end line, a fixture that never reported,
an end count that disagrees and an unknown fixture are each refused. The
real runner must name at least one fixture, and its planted-failure branch
must exist so the lane's failure path stays reachable.
"""

import production_fixtures_verdict as verdict
from pass_line import CaseCount, report_pass

CASES = CaseCount()


def expect(found: list[str], needle: str, case: str) -> None:
    CASES.note()
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a problem naming {needle!r}, got {found}")


def main() -> int:
    text = verdict.RUNNER.read_text(encoding="ascii")
    names = verdict.expected(text)
    CASES.note()
    if not names or f"report {verdict.PLANTED} " not in text:
        raise SystemExit(f"runner: fixtures {names}, planted branch missing?")
    ok = "".join(f"fixture {name}: ok\r\n" for name in names)
    end = f"fixtures: end {len(names)} ok\r\n"
    CASES.note()
    if verdict.problems("boot\n" + ok + end + "~ # \n", names):
        raise SystemExit("a clean run was refused")
    first = names[0]
    failed = ok.replace(f"fixture {first}: ok", f"fixture {first}: FAILED")
    expect(verdict.problems(failed + f"fixtures: end {len(names) - 1} ok 1 failed\n",
                            names), "FAILED", "failed fixture")
    expect(verdict.problems(ok, names), "did not finish", "missing end line")
    expect(verdict.problems(end, names), "did not report", "fixture never ran")
    expect(verdict.problems(ok + f"fixtures: end {len(names) + 1} ok\n", names),
           "disagrees", "end count")
    expect(verdict.problems(ok + "fixture stray: ok\n" + end, names),
           "not one the runner names", "unknown fixture")
    expect(verdict.problems(ok + ok + end, names), "reported twice", "duplicate")
    expect(verdict.problems(end, []), "names no fixture", "empty runner")
    report_pass("production-fixtures controls",
                "a failed, missing, unknown or duplicated fixture and a "
                "missing or wrong end line are refused",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
