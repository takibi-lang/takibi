#!/usr/bin/env python3
"""Controls for the cold-time budgets of buildcheck_range_obligations.py.

GitHub issues #1182, #1186, #1319: cached times that a busy host inflated
must not fail a build, and a real overrun must. Each case runs the check's
own main() on planted obligations with a solver stand-in, a cache directory
of its own (never the shared one) and small budgets, so that no case waits
for seconds.
"""

import contextlib
import hashlib
import io
import os
import pathlib
import sys
import tempfile
from unittest.mock import patch

import buildcheck_range_obligations as subject
from pass_line import CaseCount, report_pass

# Speaks the part of z3 that the check uses: an answer for each (check-sat)
# after a pause, the (echo) marker, and one log line for each query.
SOLVER = """\
#!/usr/bin/env python3
import sys, time
for line in sys.stdin:
    if line.startswith("(check-sat)"):
        with open({log!r}, "a") as log:
            log.write("query\\n")
        time.sleep({pause})
        print({answer!r}, flush=True)
    elif line.startswith("(echo "):
        print(line.split('"')[1], flush=True)
"""

COUNT = 3


class Case:
    def __init__(self, root: pathlib.Path, rule: str = "init",
                 answer: str = "unsat", pause: float = 0.0):
        self.facts = root / "planted.o.facts" / "rangeobl"
        self.cache = root / "cache"
        self.log = root / "queries"
        self.solver = root / "solver"
        self.facts.mkdir(parents=True)
        self.cache.mkdir()
        self.log.touch()
        self.solver.write_text(SOLVER.format(log=str(self.log), pause=pause,
                                             answer=answer))
        self.solver.chmod(0o755)
        self.entries = []
        for number in range(COUNT):
            body = (f"{subject.INIT_HEADER}\n; rule: {rule}\n"
                    f"(set-logic QF_LIA)\n(assert (= {number} 9))\n(check-sat)\n")
            digest = hashlib.md5(body.encode()).hexdigest()
            (self.facts / f"{digest}.smt2").write_text(body)
            key = hashlib.md5(("canonical-v1\n" + subject.canonical(body))
                              .encode()).hexdigest()
            self.entries.append(self.cache / key)

    def plant(self, text: str) -> None:
        for entry in self.entries:
            entry.write_text(text)

    def queries(self) -> int:
        return len(self.log.read_text().splitlines())

    def run(self, note: float, init: float, layout: float) -> tuple[int, str]:
        for stats in (subject.INIT_STATS, subject.INDEX_STATS,
                      subject.LAYOUT_STATS):
            stats.update(count=0, seconds=0.0)
        output = io.StringIO()
        with patch.object(subject, "find_z3",
                          lambda: (str(self.solver), self.cache)), \
                patch.object(subject, "INIT_NOTE_SECONDS", note), \
                patch.object(subject, "INIT_BUDGET_SECONDS", init), \
                patch.object(subject, "LAYOUT_BUDGET_SECONDS", layout), \
                patch.dict(os.environ, TAKIBI_PROOF_BUDGET="enforce"), \
                contextlib.redirect_stdout(output):
            status = subject.main(["check", str(self.facts)])
        return status, output.getvalue()


def main() -> int:
    cases = CaseCount()
    failures = []

    def expect(name, case, limits, status, queries, wanted=(), unwanted=()):
        cases.note()
        got, output = case.run(*limits)
        problems = []
        if got != status:
            problems.append(f"status {got}, expected {status}")
        if case.queries() != queries:
            problems.append(f"{case.queries()} queries, expected {queries}")
        problems += [f"no {text!r}" for text in wanted if text not in output]
        problems += [f"unexpected {text!r}" for text in unwanted if text in output]
        problems += [f"left {path.name}" for path in case.cache.glob(".new-*")]
        if problems:
            failures.append(f"{name}: {'; '.join(problems)}\n{output}")

    with tempfile.TemporaryDirectory(prefix="takibi-obligation-budget-") as tmp:
        roots = (pathlib.Path(tmp) / str(n) for n in range(100))
        ample = (50.0, 100.0, 100.0)

        for rule in ("init", "index", "size-value"):
            case = Case(next(roots), rule)
            case.plant("99.0")
            expect(f"inflated {rule} times are measured again", case, ample,
                   0, COUNT, ["PASS range-obligations"], ["NOTE", "FAIL"])
            if any(float(entry.read_text()) >= 50 for entry in case.entries):
                failures.append(f"{rule}: the old times are still cached")
            expect(f"the new {rule} times are then used", case, ample,
                   0, COUNT, ["PASS range-obligations"], ["NOTE", "FAIL"])

        case = Case(next(roots))
        case.plant("1.0")
        expect("times below the note's threshold are used as they are", case,
               ample, 0, 0, ["3.00 s cold z3 time"], ["NOTE"])

        where = "planted.o.facts"
        for rule, line, limits in (
                ("init", "init-obligation-budget", (0.01, 0.02, 100.0)),
                ("size-value", "layout-obligation-budget", (50.0, 100.0, 0.02))):
            case = Case(next(roots), rule, pause=0.02)
            case.plant("99.0")
            expect(f"a real {rule} overrun fails", case, limits, 1, COUNT,
                   [f"FAIL {line}", where], ["PASS range-obligations"])
            case = Case(next(roots), rule, pause=0.02)
            expect(f"a real {rule} overrun fails without a cache entry", case,
                   limits, 1, 2 * COUNT, [f"FAIL {line}"])

        case = Case(next(roots), pause=0.02)
        case.plant("99.0")
        expect("a measured time past the threshold is a note", case,
               (0.01, 100.0, 100.0), 0, COUNT,
               ["NOTE init-obligation-budget", where, "% of the 100.0 s budget",
                "PASS range-obligations"], ["FAIL"])

        for answer in ("sat", "unknown"):
            case = Case(next(roots), answer=answer)
            case.plant("99.0")
            # The batch, the retry alone, and for `sat` the counterexample.
            asked = COUNT * (3 if answer == "sat" else 2)
            expect(f"{answer} at the second measurement fails", case, ample,
                   1, asked, ["FAIL range-obligations", f": {answer} "])
            if any(entry.exists() for entry in case.entries):
                failures.append(f"{answer}: an unproved entry is still cached")

        for text in ("", "1.2x"):
            case = Case(next(roots))
            case.plant(text)
            expect(f"an entry {text!r} without a time is solved", case, ample,
                   0, COUNT, ["PASS range-obligations"])

    if failures:
        print("\n".join(f"FAIL obligation-budget controls: {f}" for f in failures))
        return 1
    report_pass("obligation-budget-controls",
                "inflated cached times are measured again and a real overrun "
                "or an unproved obligation still fails", cases=cases.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
