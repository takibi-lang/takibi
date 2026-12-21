#!/usr/bin/env python3
"""Every kernel and linux_user .tkb file is compiled by some land-gate lane
(GitHub issues #1973, #1976).

#1972: kernel/drivers/video/fb.tkb was compiled only by riscv32-kernel-soc-fb,
which no land gate runs, so a compiler change (#1927) broke it unseen. This
check reads what the gate run actually compiled and names every tracked
kernel/**/*.tkb and linux_user/**/*.tkb file (SCOPE) that no compile read.

The coverage comes from the build's own records, not a hand list:

- `*.srcs` files under a TAKIBI_SOURCE_RECORD directory: the compiler writes
  one per compile that passed every check, listing its use closure
  (bin/main.ml, #1973). allcheck exports the variable for all its lanes.
- `deps.d` files (the compiler's --facts depfile, #1949) and `*.inputs`
  files (the kernel recipes' input records, #1963) under a build directory:
  a kernel image that was up to date was not recompiled in this run, and
  its depfile is the record of the compile that made it.

A file no lane compiles is exempt only by a row of
scripts/kernel_source_coverage_exempt.tsv with its reason. A row for a file
the records do cover, or for a file that no longer exists, fails: the
exemption list only shrinks.

  buildcheck_kernel_source_coverage.py [--exempt TSV] RECORD_PATH...
  buildcheck_kernel_source_coverage.py --reset DIR   empty the record dir
  buildcheck_kernel_source_coverage.py --control

allcheck runs it after its lanes. A record directory a missing path names
counts as empty, so a run whose lanes wrote no record fails. Locally,
kernel/build may hold depfiles of objects a gate lane no longer builds;
land's `make clean` removes them, so the land verdict reads only this run.
"""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXEMPT = ROOT / "scripts" / "kernel_source_coverage_exempt.tsv"
# Top-level trees whose .tkb files must be compiled by a gate lane (#1976
# added linux_user). test/ holds negative and fixture sources by design.
SCOPE = ("kernel", "linux_user")


def kernel_sources(root=ROOT):
    out = subprocess.run(["git", "ls-files", "-z", "--"]
                         + ["%s/*.tkb" % top for top in SCOPE],
                         cwd=root, capture_output=True, text=True, check=True)
    return {p for p in out.stdout.split("\0") if p}


def load_exempt(path):
    rows = {}
    failures = []
    for number, line in enumerate(pathlib.Path(path).read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 2 or not fields[1].strip():
            failures.append("%s:%d: want <file><TAB><reason>" % (path, number))
            continue
        rows[fields[0]] = fields[1]
    return rows, failures


def record_files(paths):
    for path in paths:
        path = pathlib.Path(path)
        if path.is_file():
            yield path
            continue
        for top, _, names in os.walk(path):
            for name in names:
                if name == "deps.d" or name.endswith((".srcs", ".inputs")):
                    yield pathlib.Path(top) / name


def record_tokens(path):
    text = path.read_text(errors="replace")
    if path.name == "deps.d":
        # make syntax: `target: dep dep \` lines.
        text = text.replace("\\\n", " ")
        return [t for t in text.split() if not t.endswith(":")]
    return text.split()


def covered_sources(paths, root=ROOT):
    """Repository-relative in-SCOPE .tkb paths the records name."""
    root = pathlib.Path(root).resolve()
    covered = set()
    count = 0
    for record in record_files(paths):
        count += 1
        tokens = record_tokens(record)
        for token in tokens:
            if not token.endswith(".tkb"):
                continue
            # deps.d and .inputs paths are relative to the make directory
            # (the repository root); .srcs paths are absolute. A path in a
            # symlinked scratch tree resolves to the checkout's file.
            p = pathlib.Path(token)
            if not p.is_absolute():
                p = root / p
            try:
                rel = p.resolve().relative_to(root)
            except ValueError:
                continue
            if rel.parts and rel.parts[0] in SCOPE:
                covered.add(rel.as_posix())
    return covered, count


def check(sources, covered, exempt, record_count):
    failures = []
    if record_count == 0:
        failures.append("no compile records found: was TAKIBI_SOURCE_RECORD set for the lanes?")
    for path in sorted(sources - covered - set(exempt)):
        failures.append("%s: compiled by no gate lane; add a compile step "
                        "that reaches it, or an exemption row with its reason" % path)
    for path in sorted(set(exempt)):
        if path not in sources:
            failures.append("%s: exemption row names no tracked in-scope source; "
                            "delete the row" % path)
        elif path in covered:
            failures.append("%s: exempt but a gate lane compiled it; delete "
                            "the row (the list only shrinks)" % path)
    return failures


REFUSED = []


def control():
    """A planted file no record names fails, and so does a stale row."""
    sources = {"kernel/a.tkb", "kernel/planted.tkb", "kernel/old.tkb",
               "linux_user/u/main.tkb", "linux_user/planted.tkb"}
    with tempfile.TemporaryDirectory() as tmp:
        rec = pathlib.Path(tmp) / "x.srcs"
        rec.write_text(str(ROOT / "kernel/a.tkb") + "\n" + str(ROOT / "kernel/old.tkb") + "\n"
                       + str(ROOT / "linux_user/u/main.tkb") + "\n"
                       + str(ROOT / "test/outside.tkb") + "\n")
        dep = pathlib.Path(tmp) / "o" / "main.o.facts"
        dep.mkdir(parents=True)
        (dep / "deps.d").write_text("kernel/build/main.o: kernel/a.tkb \\\n  kernel/b.tkb\n")
        covered, count = covered_sources([tmp])
    want_cov = {"kernel/a.tkb", "kernel/old.tkb", "kernel/b.tkb",
                "linux_user/u/main.tkb"}
    if covered != want_cov or count != 2:
        return ["control: records parsed as %s from %d files, want %s from 2"
                % (sorted(covered), count, sorted(want_cov))]
    failures = check(sources, covered, {"kernel/old.tkb": "r", "kernel/gone.tkb": "r"}, count)
    problems = []
    for needle in ("kernel/planted.tkb: compiled by no gate lane",
                   "linux_user/planted.tkb: compiled by no gate lane",
                   "kernel/old.tkb: exempt but",
                   "kernel/gone.tkb: exemption row names no"):
        if not any(f.startswith(needle) for f in failures):
            problems.append("control: no failure '%s' in %s" % (needle, failures))
        else:
            REFUSED.append(needle)
    if len(failures) != 4:
        problems.append("control: want 4 failures, got %s" % failures)
    planted = {"kernel/planted.tkb", "linux_user/planted.tkb"}
    if check(sources - planted, covered, {}, count) != []:
        problems.append("control: a fully covered tree failed")
    if not check(set(), set(), {}, 0):
        problems.append("control: no records passed")
    else:
        REFUSED.append("no records")
    return problems


def main(argv):
    if argv == ["--control"]:
        problems = control()
        for p in problems:
            print("FAIL " + p, file=sys.stderr)
        if problems:
            return 1
        report_pass("kernel-source-coverage-control",
                    "a planted uncompiled kernel or linux_user file, a covered exempt row, a row "
                    "for a missing file and an empty record set fail",
                    refused=len(REFUSED))
        return 0
    if len(argv) == 2 and argv[0] == "--reset":
        shutil.rmtree(argv[1], ignore_errors=True)
        os.makedirs(argv[1])
        return 0
    exempt_path = EXEMPT
    if argv[:1] == ["--exempt"]:
        exempt_path, argv = argv[1], argv[2:]
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    exempt, failures = load_exempt(exempt_path)
    covered, count = covered_sources(argv)
    sources = kernel_sources()
    failures += check(sources, covered, exempt, count)
    for f in failures:
        print("FAIL kernel-source-coverage: " + f, file=sys.stderr)
    if failures:
        return 1
    report_pass("kernel-source-coverage",
                "%d kernel/linux_user sources: %d compiled by the gate lanes (%d records), "
                "%d exempt with a reason" % (len(sources), len(covered & sources),
                                             count, len(exempt)),
                sources=len(sources), records=count)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
