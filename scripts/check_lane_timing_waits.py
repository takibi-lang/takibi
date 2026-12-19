#!/usr/bin/env python3
"""Every timed lane's lease and land.lock waits sit inside its receipt.

GitHub issue #1891 (follow-up of #1879). A Makefile lane timed by
`scripts/lane_timing.sh begin <lane>` ... `end <lane>` records its wall time
and the land.lock waits that started after `begin` (the receipt's land_wait
field). A wait that runs before `begin` -- `$(WORKER_LAND_WAIT)`, a direct
resource_lease_land_wait / resource_lease_worker_land_wait, or a
`vcpu_lease_run.sh` lease -- is charged to no receipt, so the worker summary
reads a lane that sat behind a land for minutes as fast and the wait as
nobody's (#1879: slowcheck waited before it stamped).

The rule, over the Makefile's rules (backslash continuations joined,
comment-only recipe lines skipped): in a rule whose recipe runs
`lane_timing.sh begin`, every wait line comes after that `begin` and before
the matching `end`. Rules without `begin` (untimed targets such as allbuild
or the FPGA lanes) are not held to it. Lexical; the control plants the old
slowcheck order and a wait after `end`.

GitHub issue #1899, the same class from the other side: a recipe line that
runs `timeout` around a QEMU runner (a run_*qemu* script, qemu.sh or
$(KERNEL_PRODUCTION_BOOT_RUNNER)) takes its vCPU lease inside the timeout
unless `vcpu_lease_run.sh` precedes `timeout` on that line, so a lane queued
behind others is killed before its guest starts (land queue 21: exit 124
with 0.0s held). Such a line must lease first.

GitHub issue #1906: a Python runner that takes its lease through
qemu_vcpu_lease.lease() is a QEMU runner whatever its name
(run_kernel_churn.py, run_kernel_load.py); those are found from the tree,
so `timeout` around one is held to the same rule.
"""

import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import kernel_tree

ROOT = pathlib.Path(__file__).resolve().parent.parent

WAIT = re.compile(r"\$\(WORKER_LAND_WAIT\)|resource_lease_(?:worker_)?land_wait"
                  r"|vcpu_lease_run\.sh")
BEGIN = re.compile(r"lane_timing\.sh begin (\S+)")
END = re.compile(r"lane_timing\.sh end (\S+)")


def timed_qemu(extra=()):
    names = "".join("|" + re.escape(n) for n in sorted(extra))
    return re.compile(r"\btimeout\b.*(?:run_\w*qemu\w*|qemu\.sh"
                      r"|\$\(KERNEL_PRODUCTION_BOOT_RUNNER\)" + names + ")")


def leasing_python():
    """Python files that take the vCPU lease through qemu_vcpu_lease."""
    found = set()
    for path in list((ROOT / "scripts").glob("*.py")) + kernel_tree(ROOT, "*.py"):
        if path.name != "qemu_vcpu_lease.py" and re.search(
                r"^from qemu_vcpu_lease import|^import qemu_vcpu_lease",
                path.read_text(encoding="utf-8", errors="replace"), re.M):
            found.add(path.name)
    return found


TIMED_QEMU = timed_qemu()
RULE = re.compile(r"^([A-Za-z0-9_.%/$()-][^:=\t#]*):(?!=)")


def rules(text: str):
    """(target line, [(line number, logical recipe line)]) per rule."""
    lines = text.split("\n")
    current = None
    i = 0
    while i < len(lines):
        start = i
        line = lines[i]
        while line.endswith("\\") and i + 1 < len(lines):
            i += 1
            line = line[:-1] + " " + lines[i].lstrip("\t")
        i += 1
        if line.startswith("\t"):
            if current is not None and not re.match(r"\t@?#", line):
                current[1].append((start + 1, line))
            continue
        if RULE.match(line):
            if current is not None:
                yield current
            current = (line.split(":", 1)[0].strip(), [])
        elif line.strip() and not line.startswith("#"):
            if current is not None:
                yield current
            current = None
    if current is not None:
        yield current


def problems_in(text: str, timed=None) -> list:
    timed = timed or TIMED_QEMU
    found = []
    for target, recipe in rules(text):
        for number, line in recipe:
            m = timed.search(line)
            if m and "vcpu_lease_run.sh" not in line[:m.start()]:
                found.append(f"Makefile:{number}: {target} times a QEMU runner "
                             f"whose vCPU lease wait falls inside the timeout; "
                             f"lease first with vcpu_lease_run.sh (#1899)")
        begin = next((n for n, l in recipe if BEGIN.search(l)), None)
        if begin is None:
            continue
        end = next((n for n, l in recipe if END.search(l) and n > begin), None)
        for number, line in recipe:
            if WAIT.search(line) and not BEGIN.search(line) and not (
                    number > begin and (end is None or number < end)):
                found.append(f"Makefile:{number}: {target}'s wait is outside its "
                             f"lane_timing begin/end (begin at {begin}, end at "
                             f"{end}): {line.strip()[:80]}")
    return found


def control() -> bool:
    good = ("slowcheck:\n"
            "\t@bash scripts/lane_timing.sh begin slowcheck\n"
            "\t@$(WORKER_LAND_WAIT)\n"
            "\t@bash scripts/run_check_lane.sh slowcheck\n"
            "\t@bash scripts/lane_timing.sh end slowcheck 0\n"
            "allbuild:\n\t@$(WORKER_LAND_WAIT)\n\t@$(MAKE) x\n")
    old_order = good.replace(
        "\t@bash scripts/lane_timing.sh begin slowcheck\n\t@$(WORKER_LAND_WAIT)\n",
        "\t@$(WORKER_LAND_WAIT)\n\t@bash scripts/lane_timing.sh begin slowcheck\n")
    after_end = good.replace("end slowcheck 0\n",
                             "end slowcheck 0\n\t@bash scripts/vcpu_lease_run.sh 4 q\n")
    direct = ("m: b \\\n  c\n"
              "\t@bash -c '. scripts/vcpu_lease.sh; resource_lease_land_wait m'\n"
              "\t@bash scripts/lane_timing.sh begin m\n"
              "\t@bash scripts/lane_timing.sh end m 0\n")
    leased = ("p:\n\t@bash scripts/vcpu_lease_run.sh 4 timeout 120 env A=1 "
              "bash $(KERNEL_PRODUCTION_BOOT_RUNNER)\n")
    unleased = "p:\n\t@timeout --foreground 120 \\\n\t\tbash scripts/run_kernel_shell_qemu.sh\n"
    churn = timed_qemu({"run_kernel_churn.py"})
    unleased_py = "c:\n\t@timeout 900 python3 scripts/run_kernel_churn.py --platform qemu\n"
    leased_py = ("c:\n\t@bash scripts/vcpu_lease_run.sh 4 timeout 900 "
                 "python3 scripts/run_kernel_churn.py\n")
    return (not problems_in(good) and not problems_in(leased)
            and all(len(problems_in(t)) == 1
                    for t in (old_order, after_end, direct, unleased))
            and len(problems_in(unleased_py, churn)) == 1
            and not problems_in(leased_py, churn))


def main() -> int:
    if not control():
        print("FAIL lane-timing-waits: the control plants a wait before `begin` "
              "(the old slowcheck order) or a timeout around an unleased QEMU "
              "runner (#1899) and the check did not refuse it "
              "(or refused the fixed order)", file=sys.stderr)
        return 1
    text = (ROOT / "Makefile").read_text(encoding="utf-8")
    problems = problems_in(text, timed_qemu(leasing_python()))
    if problems:
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        print("FAIL lane-timing-waits: a wait outside the receipt is charged to "
              "no lane (#1879, #1891)", file=sys.stderr)
        return 1
    timed = sum(1 for _, r in rules(text) if any(BEGIN.search(l) for _, l in r))
    report_pass("lane-timing-waits",
                f"{timed} timed Makefile lane(s) keep their lease and land.lock "
                "waits inside lane_timing begin/end", lines=timed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
