#!/usr/bin/env python3
"""Controls for the multi-vCPU QEMU tick-window check, in both directions."""

import pathlib
import shutil
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass

REPO = pathlib.Path(__file__).resolve().parent.parent
CHECK = "check_qemu_smp_tick_window.py"
CASES = CaseCount()

SMP_SH = "#!/bin/sh\nqemu-system-aarch64 -machine virt -smp 4 -m 1024\n"
SMP_PY = "#!/usr/bin/env python3\nargs = ['-smp', str(4), '-m', '8M']\n"
ICOUNT_PY = ("#!/usr/bin/env python3\n"
             "args = ['-smp', '4'] + ['-icount', 'shift=0,sleep=off']\n")
DECLARED = "#!/bin/sh\n# qemu-tick-window: parallel race windows\n" + SMP_SH[10:]
NO_REASON = "#!/bin/sh\n# qemu-tick-window: parallel\n" + SMP_SH[10:]
BAD_KIND = "#!/bin/sh\n# qemu-tick-window: fast it is quick\n" + SMP_SH[10:]
COMMENT_ICOUNT = "#!/bin/sh\n# we once passed -icount here\n" + SMP_SH[10:]
COMMENT_SMP = "#!/bin/sh\n# -smp 4 was here\nqemu-system-aarch64 -m 1\n"


def run(name, body):
    CASES.note()
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "scripts").mkdir()
        for copied in (CHECK, "pass_line.py"):
            shutil.copy(REPO / "scripts" / copied, root / "scripts" / copied)
        # A compliant runner beside the case, so the scan is never empty.
        (root / "scripts" / "run_clean_qemutest.py").write_text(ICOUNT_PY)
        (root / "scripts" / name).write_text(body)
        done = subprocess.run(
            [sys.executable, f"scripts/{CHECK}"], cwd=root,
            capture_output=True, text=True,
            env={"PATH": "/usr/bin:/bin",
                 "PYTHONPATH": str(root / "scripts")})
        return done.returncode


def main():
    failures = []
    if run("run_case_qemutest.sh", SMP_SH) == 0:
        failures.append("a shell runner with -smp and no window passed")
    if run("run_case_qemutest.py", SMP_PY) == 0:
        failures.append("a Python runner with '-smp' and no window passed")
    if run("run_case_qemutest.sh", NO_REASON) == 0:
        failures.append("a declared kind with no reason passed")
    if run("run_case_qemutest.sh", BAD_KIND) == 0:
        failures.append("an unknown kind passed")
    if run("run_case_qemutest.sh", COMMENT_ICOUNT) == 0:
        failures.append("-icount only in a comment passed")
    if run("run_case_qemutest.py", ICOUNT_PY) != 0:
        failures.append("a runner passing -icount was refused")
    if run("run_case_qemutest.sh", DECLARED) != 0:
        failures.append("a declared parallel window was refused")
    if run("run_case_qemutest.sh", COMMENT_SMP) != 0:
        failures.append("-smp only in a comment was held to the rule")
    if run("helper_qemu.sh", SMP_SH) != 0:
        failures.append("a non-runner file was held to the rule")
    if failures:
        for line in failures:
            print(f"FAIL qemu-smp-tick-window controls: {line}", file=sys.stderr)
        return 1
    report_pass("qemu-smp-tick-window controls",
                f"{CASES.ran} cases -- shell and Python -smp without a window, "
                "an empty reason, an unknown kind and a comment-only -icount "
                "are refused; -icount, a declared window, a comment-only -smp "
                "and non-runner files pass", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
