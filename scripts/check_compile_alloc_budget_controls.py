#!/usr/bin/env python3
"""Controls for buildcheck_compile_alloc_budget.py (GitHub issue #923).

The pre-#917 allocation, one word over each budget,
a malformed count and an unknown target must be refused; each budget itself
and historical measurements inside current headroom must pass. The Makefile
must run the check for each target that has a budget (#2741: the RPi5 build
wrote its count and nothing read it).
"""

import pathlib
import sys

from buildcheck_compile_alloc_budget import BUDGET_WORDS, check
from control_patch import replace_once
from pass_line import CaseCount, report_pass

MAKEFILE = pathlib.Path(__file__).resolve().parent.parent / "Makefile"


def unwired(makefile: str) -> list[str]:
    """The targets whose count no recipe line hands to the check."""
    recipes = {line.strip() for line in makefile.splitlines()
               if line.startswith("\t")}
    return [target for target in BUDGET_WORDS
            if f"python3 scripts/buildcheck_compile_alloc_budget.py {target} "
               "$@.facts/allocwords" not in recipes]


def main() -> int:
    cases = CaseCount()
    failures = []
    refused = {
        "pre-#917 allocation": ("qemu", "6600000000\n"),
        "empty file": ("qemu", ""),
        "float": ("qemu", "9.0e8\n"),
        "unknown target": ("rpi4", "1\n"),
    }
    for target, budget in BUDGET_WORDS.items():
        refused[f"one word over {target}"] = (target, f"{budget + 1}\n")
    for name, (target, text) in refused.items():
        cases.note()
        if check(target, text) is None:
            failures.append(f"{name}: accepted")
    accepted = {
        **{f"exactly the {target} budget": (target, f"{budget}\n")
           for target, budget in BUDGET_WORDS.items()},
        "post-#995 measurement": ("qemu", "471111858\n"),
        # Historical counts are observations, not permanent rejection limits.
        "historical pre-#921 count now within headroom": ("qemu", "903223947\n"),
        # The approved RootHeld refresh is above this historical count.
        "historical pre-#995 count now within headroom": ("qemu", "690697545\n"),
    }
    for name, (target, text) in accepted.items():
        cases.note()
        error = check(target, text)
        if error is not None:
            failures.append(f"{name}: refused: {error}")
    makefile = MAKEFILE.read_text()
    cases.note()
    for target in unwired(makefile):
        failures.append(f"the Makefile does not check the {target} compile")
    for target in BUDGET_WORDS:
        cases.note()
        planted = replace_once(
            makefile,
            f"buildcheck_compile_alloc_budget.py {target} $@.facts/allocwords",
            "", "Makefile")
        if target not in unwired(planted):
            failures.append(f"a Makefile without the {target} check: accepted")
    for failure in failures:
        print(f"ERROR\tcompile-alloc-budget-controls: {failure}")
    if failures:
        print("FAIL compile-alloc-budget controls")
        return 1
    report_pass("compile-alloc-budget controls",
                "the pre-#917 count, one word over each budget, malformed counts, "
                "an unknown target and an unwired target are refused; each budget "
                "and in-budget measurements pass",
                cases=cases.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
