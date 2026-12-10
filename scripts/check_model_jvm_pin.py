#!/usr/bin/env python3
"""Every model-check JVM runs with pinned parallelism (GitHub issue #1598).

A JVM sizes its GC and compiler thread pools from the CPUs it sees. A TLC or
Apalache JVM on the 24-thread host started about 18 parallel GC threads, and
with eight of them at once beside other workers those threads spin and yield
for CPU: the green land of f8646c028, beside three workers, spent 810 CPU s
more in modelcheck than the quiet d9e897ff2 with no model changed. The lane
budget sums CPU seconds (check_lane_budget.py), so they must not depend on
host load. modelcheck already runs MODELCHECK_JOBS JVMs side by side, and
each one runs TLC with one worker, so a JVM is given one CPU's worth of
threads: JVM_PIN below.

Checked lexically, in every place a model-check JVM starts:

  scripts/run_tlc.sh            its JVM_PIN array, passed to every TLC run
                                modelcheck queues
  scripts/run_model_checks.sh   exports JVM_ARGS (read by apalache-mc) with
                                the pin and an explicit heap: setting
                                JVM_ARGS drops apalache-mc's default -Xmx
  scripts/validate_protocol_trace.py, validate_log_ring_trace.py
                                every ["java", ...] list carries the pin
                                (the trace controls modelcheck runs)

Exit code only (0 = pass, 1 = fail).
"""
from __future__ import annotations

import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
JVM_PIN = ("-XX:ActiveProcessorCount=1", "-XX:ParallelGCThreads=1",
           "-XX:ConcGCThreads=1")
VALIDATORS = ("scripts/validate_protocol_trace.py", "scripts/validate_log_ring_trace.py")


def tlc_problems(text: str) -> list[str]:
    match = re.search(r"^JVM_PIN=\(([^)]*)\)", text, re.M)
    if not match:
        return ["scripts/run_tlc.sh: no JVM_PIN=(...) array"]
    problems = [f"scripts/run_tlc.sh: JVM_PIN lacks {flag}"
                for flag in JVM_PIN if flag not in match.group(1).split()]
    if not re.search(r'^java\b[^\n]*"\$\{JVM_PIN\[@\]\}"', text, re.M):
        problems.append('scripts/run_tlc.sh: the java line does not pass "${JVM_PIN[@]}"')
    return problems


def apalache_problems(text: str) -> list[str]:
    match = re.search(r'^export JVM_ARGS="([^"]*)"', text, re.M)
    if not match:
        return ["scripts/run_model_checks.sh: no `export JVM_ARGS=\"...\"` for apalache-mc"]
    words = match.group(1).split()
    problems = [f"scripts/run_model_checks.sh: JVM_ARGS lacks {flag}"
                for flag in JVM_PIN if flag not in words]
    if not any(w.startswith("-Xmx") for w in words):
        problems.append("scripts/run_model_checks.sh: JVM_ARGS sets no -Xmx, "
                        "so apalache-mc's default heap would be dropped")
    return problems


def validator_problems(name: str, text: str) -> list[str]:
    calls = re.findall(r'\["java",(.*?)\]', text, re.S)
    if not calls:
        return [f"{name}: no [\"java\", ...] call found"]
    return [f"{name}: a java call does not pass *JVM_PIN"
            for call in calls if not re.search(r"\*(?:\w+\.)?JVM_PIN\b", call)]


def problems(root: pathlib.Path = ROOT) -> list[str]:
    found = tlc_problems((root / "scripts/run_tlc.sh").read_text())
    found += apalache_problems((root / "scripts/run_model_checks.sh").read_text())
    for name in VALIDATORS:
        found += validator_problems(name, (root / name).read_text())
    return found


def main() -> int:
    sys.path.insert(0, str(ROOT / "scripts"))
    from validate_protocol_trace import JVM_PIN as python_pin
    found = problems()
    if tuple(python_pin) != JVM_PIN:
        found.append("scripts/validate_protocol_trace.py: JVM_PIN differs from "
                     "check_model_jvm_pin.py's")
    for problem in found:
        print(f"FAIL model-jvm-pin: {problem}")
    if found:
        return 1
    report_pass("model-jvm-pin", f"TLC, Apalache and {len(VALIDATORS)} trace validators "
                "run with pinned JVM parallelism", sites=2 + len(VALIDATORS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
