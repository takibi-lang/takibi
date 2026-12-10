#!/usr/bin/env python3
"""Planted controls for check_model_jvm_pin.py (GitHub issue #1598)."""
from check_model_jvm_pin import (ROOT, VALIDATORS, apalache_problems, problems,
                                 tlc_problems, validator_problems)
from control_patch import replace_once
from pass_line import CaseCount, report_pass


def main() -> int:
    cases = CaseCount()
    tlc = (ROOT / "scripts/run_tlc.sh").read_text()
    runner = (ROOT / "scripts/run_model_checks.sh").read_text()
    validator = (ROOT / VALIDATORS[0]).read_text()
    cases.note()
    assert not problems(), "the tree as it is passes"
    cases.note()
    assert tlc_problems(replace_once(tlc, " -XX:ParallelGCThreads=1", "")), \
        "a TLC pin missing its GC thread count is refused"
    cases.note()
    assert tlc_problems(replace_once(tlc, ' "${JVM_PIN[@]}"', "")), \
        "a TLC java line that drops the pin is refused"
    cases.note()
    assert apalache_problems(replace_once(runner, " -XX:ActiveProcessorCount=1", "")), \
        "an Apalache JVM_ARGS without the CPU count is refused"
    cases.note()
    assert apalache_problems(replace_once(runner, "-Xmx4096m ", "")), \
        "an Apalache JVM_ARGS that drops the default heap is refused"
    cases.note()
    assert apalache_problems(replace_once(runner, "export JVM_ARGS=", "JVM_ARGS=")), \
        "a JVM_ARGS apalache-mc does not inherit is refused"
    cases.note()
    assert validator_problems("v", replace_once(validator, " *JVM_PIN,", "")), \
        "a trace validator java call without the pin is refused"
    report_pass("model-jvm-pin controls", f"{cases.ran} planted shapes behave",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
