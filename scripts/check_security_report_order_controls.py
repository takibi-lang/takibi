#!/usr/bin/env python3
"""Planted violations of check_security_report_order.py are refused (#1849)."""
import sys

import check_security_report_order as policy
from control_patch import replace_once
from pass_line import CaseCount, report_pass

CASES = CaseCount()


def main() -> int:
    real = policy.source_files()
    failures = []

    def case(name, files, accept):
        CASES.note()
        problems = policy.problems_in(files)
        if (not problems) != accept:
            failures.append(f"{name}: {problems}")

    case("real maintained tree", real, True)
    floor, driver = real[policy.FLOOR], real[policy.DRIVER]
    report = "kernel_boot_report_security_list();"
    # A degrade without the phase token could run after the report.
    case("degrade without the phase", dict(real, **{policy.FLOOR: replace_once(
        floor, "phase: borrow BootPhase[boot]", "spare: usize", policy.FLOOR)}), False)
    moved = replace_once(driver, report, "", policy.DRIVER)
    # Before boot_phase_end: a later in-phase degrade would be missed.
    case("report before boot_phase_end", dict(real, **{policy.DRIVER: replace_once(
        moved, "boot_phase_end(phase);", report + " boot_phase_end(phase);",
        policy.DRIVER)}), False)
    # After the probes: back inside their silent stretch (the #1849 shape).
    case("report after contention_probes", dict(real, **{policy.DRIVER: replace_once(
        moved, "contention_probes();", "contention_probes(); " + report,
        policy.DRIVER)}), False)
    case("report dropped", dict(real, **{policy.DRIVER: moved}), False)
    case("report called twice", dict(real, **{policy.DRIVER: replace_once(
        driver, report, report + " " + report, policy.DRIVER)}), False)
    case("commented call does not count", dict(real, **{policy.DRIVER: replace_once(
        driver, report, "// " + report, policy.DRIVER)}), False)
    for failure in failures:
        print(f"ERROR\tsecurity-report-order-controls: {failure}", file=sys.stderr)
    if failures:
        print("FAIL security-report-order-controls")
        return 1
    report_pass("security-report-order-controls",
                "a degrade without the phase token and a report before "
                "boot_phase_end, after contention_probes, dropped, doubled or "
                "commented out are each refused; the real tree passes",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
