#!/usr/bin/env python3
"""The compiler test fixtures, compiled for riscv32 (GitHub issue #1575).

check <pinned.tsv> <runner output>
    test/dune's riscv32-fixtures alias reruns test/test_takibi.exe with
    TAKIBI_TEST_DEFAULT_TARGET=riscv32-unknown-none-elf: every case that
    does not select its own target compiles for RV32IMA (Zicsr, Zifencei)
    and also emits an object, so the riscv32 backend sees each fixture.
    Cases that check AArch64-only lowering or 64-bit IR text fail there by
    design; they are pinned as (group, case name) rows, shrink-only. A
    failing case not pinned is refused (a riscv32 regression, or a new
    fixture that needs a pin with its reason); a pinned case that now passes
    is refused until its row is removed. A runner that did not finish (an
    LLVM abort takes the whole process) is refused too.

run <pinned.tsv>
    Run the alias under the dune invocation lock (as
    scripts/list_dune_test_failures.sh runs dune test; the Makefile keeps
    `dune build` to $(TAKIBI) alone), then check its output.

--controls
    A planted new failure, a dropped pin, and an unfinished run are refused;
    a matching run and a line-number shift are accepted.
"""
import os
import re
import subprocess
import sys
from collections import Counter

from pass_line import CaseCount, report_pass

FAIL = re.compile(r"^[> ]*\[FAIL\]\s+(\S+)\s+\d+\s+(.*?)\s*$")
SUMMARY = re.compile(r"(?:(\d+) failures?! in|Test Successful in) "
                     r"[0-9.]+s\. (\d+) tests? run\.")
RUNNER_EXIT = re.compile(r"^runner exit (\d+)$")


def read_pinned(path):
    rows = Counter()
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            group, name, _reason = line.split("\t", 2)
            rows[(group, name)] += 1
    return rows


def parse_run(text):
    """Return (failures, tests run or None, runner exit or None)."""
    failures = Counter()
    run = exit_code = None
    for line in text.splitlines():
        m = FAIL.match(line)
        if m:
            failures[(m.group(1), m.group(2).rstrip("."))] += 1
            continue
        m = SUMMARY.search(line)
        if m:
            run = int(m.group(2))
            continue
        m = RUNNER_EXIT.match(line)
        if m:
            exit_code = int(m.group(1))
    return failures, run, exit_code


def compare(pinned, text):
    """Return the failure lines; empty when the run matches the pins."""
    seen, run, exit_code = parse_run(text)
    if run is None or exit_code not in (0, 1):
        return ["the riscv32 run did not finish (runner exit %s, summary %s)"
                " -- an LLVM abort or an uncaught exception ended it"
                % (exit_code, "present" if run is not None else "missing")]
    out = []
    for (group, name), n in sorted((seen - pinned).items()):
        out.append("case fails for riscv32 and is not pinned (x%d) %s: %s"
                   % (n, group, name))
    for (group, name), n in sorted((pinned - seen).items()):
        out.append("pinned case now passes for riscv32 (x%d) %s: %s -- "
                   "remove its row" % (n, group, name))
    if (exit_code == 0) != (not seen):
        out.append("runner exit %d disagrees with %d listed failure(s)"
                   % (exit_code, sum(seen.values())))
    return out


def check(pinned_path, out_path):
    pinned = read_pinned(pinned_path)
    with open(out_path) as f:
        text = f.read()
    failures = compare(pinned, text)
    for line in failures:
        print("FAIL riscv32-fixtures: " + line, file=sys.stderr)
    if failures:
        return 1
    _seen, run, _exit = parse_run(text)
    report_pass("riscv32-fixtures",
                "%d compiler test case(s) ran with riscv32 as the default "
                "target; exactly the %d pinned in %s fail"
                % (run, sum(pinned.values()), pinned_path), cases=run)
    return 0


def controls():
    cases = CaseCount()
    pinned = Counter({("codegen", "smc4 pins the ABI"): 1,
                      ("parser", "layout is two usize fields"): 1})
    text = ("> [FAIL]        codegen   381   smc4 pins the ABI.\n"
            "  [FAIL]        parser     36   layout is two usize fields.\n"
            "2 failures! in 9.1s. 3339 tests run.\n"
            "runner exit 1\n")

    def expect(name, out, refused):
        cases.note()
        got = bool(compare(pinned, out))
        if got != refused:
            print("FAIL riscv32-fixtures control %s: refused=%s, expected %s"
                  % (name, got, refused), file=sys.stderr)
            sys.exit(1)

    expect("match", text, False)
    expect("index shift", text.replace("381", "390"), False)
    expect("planted new fixture failing riscv32",
           text.replace("2 failures!", "3 failures!").replace(
               "runner exit", "  [FAIL]        codegen   500   new fixture.\n"
               "runner exit"), True)
    expect("dropped pin", text.replace(
        "  [FAIL]        parser     36   layout is two usize fields.\n", ""),
        True)
    expect("runner aborted", "> [FAIL]        codegen   381   smc4 pins the "
           "ABI.\nLLVM ERROR: Cannot select\nrunner exit 134\n", True)
    expect("summary missing", text.replace("2 failures! in 9.1s. 3339 tests "
                                           "run.\n", ""), True)
    report_pass("riscv32-fixtures-controls",
                "planted, dropped and unfinished riscv32 runs are refused",
                cases=cases.ran)
    return 0


OUT = "_build/default/test/riscv32-fixtures.out"


def run(pinned_path):
    lock = os.environ.get("DUNE_INVOCATION_LOCK",
                          "_build/.takibi-dune-invocation.lock")
    proc = subprocess.run(["flock", lock, "dune", "build", "--root", ".",
                           "--force", "@test/riscv32-fixtures"])
    if proc.returncode != 0:
        print("FAIL riscv32-fixtures: dune exited %d" % proc.returncode,
              file=sys.stderr)
        return 1
    return check(pinned_path, OUT)


def main(argv):
    if len(argv) == 2 and argv[1] == "--controls":
        return controls()
    if len(argv) == 3 and argv[1] == "run":
        return run(argv[2])
    if len(argv) == 4 and argv[1] == "check":
        return check(argv[2], argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
