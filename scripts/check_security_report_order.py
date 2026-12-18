#!/usr/bin/env python3
"""The boot's /proc security-list report is final and early (GitHub #1849).

kernel_test_main reports /proc/takibi/security once, after boot_phase_end and
before contention_probes, so check_fdt_multibank_qemu.py reads its line before
the probes' long silent stretches. That report is the whole list only if no
degrade can happen later. The compiler supplies that half: every
security_floor_degrade borrows the BootPhase token, which boot_phase_end
sinks. This check pins both halves -- the borrow in the signature, and the
report's single call site and position -- against a later edit.
"""
import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_skeleton, kernel_tree, per_file

ROOT = Path(__file__).resolve().parent.parent
FLOOR = "kernel/kernel/security_floor.tkb"
DRIVER = "kernel/init/test_driver.tkb"
REPORT = "kernel_boot_report_security_list"


@per_file
def skeleton(text: str) -> str:
    """One file's code with comments and literals blanked, cached per text
    so the controls' planted trees re-scan only the file they change."""
    return code_skeleton(text)


def function_body(code: str, name: str) -> str | None:
    match = re.search(r"\bfn\s+" + name + r"\s*\(", code)
    if match is None:
        return None
    # Skip an effect annotation such as `!{unsafe}`: its brace is not the body.
    start = match.end()
    while True:
        start = code.find("{", start)
        if start < 0:
            return None
        if code[start - 1] != "!":
            break
        start = code.find("}", start) + 1
    depth = 0
    for i in range(start, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return code[match.start():i + 1]
    return None


def problems_in(files: dict[str, str]) -> list[str]:
    problems = []
    floor = skeleton(files.get(FLOOR, ""))
    signature = re.search(r"\bfn\s+security_floor_degrade\s*\(([^)]*)\)", floor)
    if signature is None:
        problems.append(f"{FLOOR}: security_floor_degrade not found")
    elif not re.search(r"\bborrow\s+BootPhase\s*\[", signature.group(1)):
        problems.append(f"{FLOOR}: security_floor_degrade does not borrow "
                        "BootPhase, so a degrade could follow the report")
    calls = []
    for path, text in sorted(files.items()):
        code = skeleton(text)
        for m in re.finditer(r"(?<!fn )\b" + REPORT + r"\s*\(\s*\)\s*;", code):
            calls.append((path, m.start()))
    if len(calls) != 1 or calls[0][0] != DRIVER:
        problems.append(f"{REPORT} must be called exactly once, in {DRIVER}: "
                        f"{[c[0] for c in calls]}")
        return problems
    main = function_body(skeleton(files[DRIVER]), "kernel_test_main")
    if main is None:
        problems.append(f"{DRIVER}: kernel_test_main not found")
        return problems
    end = main.find("boot_phase_end(")
    report = main.find(REPORT + "(")
    probes = main.find("contention_probes(")
    if report < 0:
        problems.append(f"{REPORT} is not called in kernel_test_main")
    elif end < 0 or report < end:
        problems.append(f"{REPORT} runs before boot_phase_end, while a "
                        "degrade can still follow it")
    elif probes < 0 or report > probes:
        problems.append(f"{REPORT} runs after contention_probes, inside "
                        "their silent stretch")
    return problems


def source_files() -> dict[str, str]:
    files = {}
    for path in kernel_tree(ROOT):
        files[str(path.relative_to(ROOT))] = path.read_text()
    return files


def main() -> int:
    files = source_files()
    problems = problems_in(files)
    for problem in problems:
        print(f"ERROR\tsecurity-report-order: {problem}", file=sys.stderr)
    if problems:
        print("FAIL security-report-order")
        return 1
    report_pass("security-report-order",
                "the /proc security list is reported once, after "
                "boot_phase_end and before contention_probes, and every "
                "security_floor_degrade borrows the boot phase (#1849)",
                files=len(files))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
