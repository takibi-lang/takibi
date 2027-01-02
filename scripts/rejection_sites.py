#!/usr/bin/env python3
"""Which places that report a compile error does a test depend on? (#2866)

An on-demand measurement, in no lane. It works on a copy of the tracked files
in a directory that it makes, never on the checkout.

1. Build the copy and list every reporting site from the typed trees
   (scripts/rejection_sites.ml, which says what a site is).
2. Rewrite the copy so that a run records the sites it reaches, and build it.
3. Run every compiler unit test alone and record which sites it reaches.
4. For each reached site, run the tests that reach it with that one site
   switched off, until one fails.

A site whose value nothing else can give is not switched off: it raises a
different exception instead, so a failing test shows only that the test reads
this report, not that the rule is needed (column `off` is `none`).

usage: rejection_sites.py WORKDIR [--jobs N] [--also-reached FILE]...
       rejection_sites.py WORKDIR --keep-compiler

WORKDIR must not exist. It receives sites.tsv, reach.tsv, result.tsv and
summary.txt. --also-reached names a file of site ids (what a run of another
lane in the copy wrote to $TAKIBI_SITE_LOG); --resume keeps the built copy of
WORKDIR and repeats the measurement with the tests as the checkout has them.
--keep-compiler only makes the instrumented compiler in WORKDIR, measures
nothing, and prints how to probe one program against it (GitHub issue #2992).
"""

from __future__ import annotations

import argparse
import collections
import concurrent.futures
import os
import pathlib
import re
import resource
import shutil
import subprocess
import sys
import tempfile
import time

REPO = pathlib.Path(__file__).resolve().parent.parent
REASONS = REPO / "scripts" / "rejection_site_reasons.tsv"
TESTS = ("test_takibi", "test_init_link", "test_stored_prefix")
TIMEOUT = 120

# Where a collected list of errors is read, and what reads it without the
# entries that a switched-off site left.
LIVE = {
    "lib/type_inf.ml": [
        ("match List.rev !collected_type_errors with",
         "match Rejection_probe.live (List.rev !collected_type_errors) with", 2),
        ("match List.rev !affine_errors with",
         "match Rejection_probe.live (List.rev !affine_errors) with", 1),
        ("match effect_contract_errors with",
         "match Rejection_probe.live effect_contract_errors with", 1),
    ],
    "lib/init_flow.ml": [
        ("match List.rev !errors with",
         "match Rejection_probe.live (List.rev !errors) with", 1),
    ],
    "lib/interface_decl.ml": [
        ("    match errors with\n",
         "    match Rejection_probe.live errors with\n", 1),
    ],
    "lib/ir_check.ml": [
        ("let reject = function\n",
         "let reject errors = match Rejection_probe.live errors with\n", 1),
    ],
}


def run(cmd: list[str], **kwargs) -> None:
    subprocess.run(cmd, check=True, **kwargs)


def build(work: pathlib.Path) -> None:
    targets = [f"test/{t}.exe" for t in TESTS] + ["bin/main.exe",
                                                  "@test/test_takibi_inputs"]
    env = dict(os.environ)
    env.pop("DUNE_ROOT", None)
    env.pop("DUNE_INSTRUMENT_WITH", None)
    run(["dune", "build", "--root", str(work), "--profile", "release",
         "--display", "quiet", *targets], env=env, cwd=work)


def copy_tree(work: pathlib.Path) -> None:
    listed = subprocess.run(
        ["git", "-C", str(REPO), "ls-files", "-z", "--cached", "--others",
         "--exclude-standard"], check=True, capture_output=True).stdout
    for name in filter(None, listed.decode().split("\0")):
        source = REPO / name
        target = work / name
        if source.is_symlink() or source.is_file():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target, follow_symlinks=False)


def instrument(work: pathlib.Path) -> None:
    cmts = sorted((work / "_build/default/lib/.takibi.objs/byte").glob("*.cmt"))
    tool = work / "_tool"
    tool.mkdir()
    shutil.copy2(REPO / "scripts/rejection_sites.ml", tool)
    run(["ocamlfind", "ocamlopt", "-package", "compiler-libs.common",
         "-linkpkg", "rejection_sites.ml", "-o", "rejection_sites"], cwd=tool)
    run([str(tool / "rejection_sites"), str(work), str(work / "sites.tsv"),
         *map(str, cmts)])
    shutil.copy2(REPO / "scripts/rejection_probe.ml", work / "lib")
    dune = work / "lib/dune"
    text = dune.read_text()
    dune.write_text(text.replace("(modules ", "(modules rejection_probe ", 1))
    for name, changes in LIVE.items():
        path = work / name
        text = path.read_text()
        for old, new, count in changes:
            if text.count(old) != count:
                sys.exit(f"{name}: expected {count} of {old!r}, found "
                         f"{text.count(old)}; update LIVE")
            text = text.replace(old, new)
        path.write_text(text)


def list_tests(test_dir: pathlib.Path) -> list[tuple[str, list[str]]]:
    """(label, command) of every unit test, each runnable alone."""
    tests = []
    env = dict(os.environ, ALCOTEST_COLOR="never", ALCOTEST_COLUMNS="100000")
    listed = subprocess.run(["./test_takibi.exe", "list"], cwd=test_dir,
                            env=env, check=True, capture_output=True,
                            text=True).stdout
    for line in listed.splitlines():
        # A name of several lines goes on in lines that start with a space.
        match = re.match(r"^(\S+)\s+(\d+)\s{2,}(.*?)\.?$", line)
        if not match:
            continue
        suite, index, name = match.groups()
        tests.append((f"{suite} {index} {name}",
                      ["./test_takibi.exe", "test",
                       "^" + re.escape(suite) + "$", index]))
    indices = collections.defaultdict(list)
    for _, command in tests:
        indices[command[2]].append(int(command[3]))
    for suite, found in indices.items():
        if sorted(found) != list(range(len(found))):
            sys.exit(f"the test list of {suite} was read with gaps")
    # These two read their fixtures from the directory of their sources.
    for other in TESTS[1:]:
        tests.append((other, [str(test_dir / f"{other}.exe")]))
    return tests


def one_test(cwd: pathlib.Path, command: list[str], out: pathlib.Path,
             env: dict[str, str]) -> tuple[bool, float]:
    started = time.monotonic()
    out.mkdir()
    command = [*command, "-o", str(out)]
    try:
        done = subprocess.run(command, cwd=cwd, env=dict(os.environ, **env),
                              capture_output=True, timeout=TIMEOUT)
        passed = done.returncode == 0
    except subprocess.TimeoutExpired:
        passed = False
    return passed, time.monotonic() - started


def cpu_seconds() -> float:
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def read_sites(path: pathlib.Path) -> list[dict[str, str]]:
    lines = path.read_text(errors="replace").splitlines()
    head = lines[0].split("\t")
    return [dict(zip(head, line.split("\t"))) for line in lines[1:]]


def reasons() -> list[tuple[str, str, str, str]]:
    if not REASONS.exists():
        return []
    rows = []
    for line in REASONS.read_text().splitlines():
        if line and not line.startswith("#"):
            rows.append(tuple(line.split("\t", 3)))
    return rows


def recorded_reason(site: dict[str, str], rows) -> str:
    """The reason of the first row that fits. `*` fits any file or function; a
    fragment `what=NAME` fits the column `what`, `text=TEXT` the whole text,
    any other a part of the text."""
    for file, function, fragment, reason in rows:
        if file not in (site["file"], "*") or function not in (site["in"], "*"):
            continue
        key, _, value = fragment.partition("=")
        if (value == site[key] if key in ("what", "text")
                else fragment in site["text"]):
            return reason
    return ""


def probe_help(work: pathlib.Path) -> str:
    """How to run one program against the instrumented compiler of WORKDIR."""
    compiler = work / "_build/default/bin/main.exe"
    run_one = f"{compiler} FILE.tkb -o {work}/probe.o"
    return "\n".join([
        "Probe one program (the compiler is the checkout as it was copied):",
        "  the sites it reaches, one id a line:",
        f"    rm -f {work}/probe.sites",
        f"    TAKIBI_SITE_LOG={work}/probe.sites {run_one}",
        "  with site ID switched off:",
        f"    TAKIBI_SITE_DISABLE=ID {run_one}",
        f"  the place of each id: {work}/sites.tsv",
        "  Add the flags that the program needs, such as"
        " --internal-allow-unused."])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("work", type=pathlib.Path)
    parser.add_argument("--jobs", type=int, default=max(1, os.cpu_count() // 2))
    parser.add_argument("--also-reached", type=pathlib.Path, action="append",
                        default=[])
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--keep-compiler", action="store_true")
    args = parser.parse_args()
    work = args.work.resolve()
    if REPO == work or REPO in work.parents:
        sys.exit("WORKDIR must be outside the checkout")
    os.nice(10)
    timings = {}
    mark, cpu = time.monotonic(), cpu_seconds()

    def lap(name: str) -> None:
        nonlocal mark, cpu
        now, used = time.monotonic(), cpu_seconds()
        timings[name] = (now - mark, used - cpu)
        mark, cpu = now, used
        print(f"{name}: {timings[name][0]:.0f} s wall, "
              f"{timings[name][1]:.0f} s CPU", flush=True)

    if args.resume:
        for source in (REPO / "test").glob("*.ml"):
            shutil.copy2(source, work / "test")
        build(work)
    else:
        work.mkdir(parents=True)
        copy_tree(work)
        build(work)
        instrument(work)
        build(work)
    lap("build")
    if args.keep_compiler:
        print(probe_help(work))
        return 0

    sites = read_sites(work / "sites.tsv")
    test_dir = work / "_build/default/test"
    tests = list_tests(test_dir)
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="reach-", dir=work))

    def cwd_of(k: int) -> pathlib.Path:
        return work / "test" if tests[k][0] in TESTS else test_dir

    def reach(k: int) -> tuple[int, bool, float, set[int]]:
        log = scratch / f"{k}.sites"
        passed, took = one_test(cwd_of(k), tests[k][1], scratch / f"{k}.d",
                                {"TAKIBI_SITE_LOG": str(log)})
        hit = ({int(n) for n in log.read_text().split()}
               if log.exists() else set())
        shutil.rmtree(scratch / f"{k}.d", ignore_errors=True)
        return k, passed, took, hit

    reached: dict[int, list[int]] = collections.defaultdict(list)
    took, failing = {}, []
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for k, passed, seconds, hit in pool.map(reach, range(len(tests))):
            took[k] = seconds
            if not passed:
                failing.append(k)
                continue
            for n in hit:
                reached[n].append(k)
    # A test that fails only beside others gets one run alone.
    for k in list(failing):
        _, passed, took[k], hit = reach(k)
        if passed:
            failing.remove(k)
            for n in hit:
                reached[n].append(k)
    lap("reach")
    with open(work / "reach.tsv", "w") as out:
        for n in sorted(reached):
            for k in sorted(reached[n], key=took.get):
                out.write(f"{n}\t{tests[k][0]}\n")

    def switch_off(site: dict[str, str]) -> tuple[str, str]:
        n = int(site["id"])
        for k in sorted(reached[n], key=lambda k: (took[k], k)):
            out = scratch / f"off-{n}-{k}.d"
            passed, _ = one_test(cwd_of(k), tests[k][1], out,
                                 {"TAKIBI_SITE_DISABLE": str(n)})
            shutil.rmtree(out, ignore_errors=True)
            if not passed:
                return site["id"], tests[k][0]
        return site["id"], ""

    wanted = [s for s in sites if int(s["id"]) in reached]
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        depends = dict(pool.map(switch_off, wanted))
    lap("switch off")

    elsewhere = set()
    for path in args.also_reached:
        elsewhere |= {int(n) for n in path.read_text().split()}
    rows = reasons()
    counts: collections.Counter = collections.Counter()
    with open(work / "result.tsv", "w") as out:
        out.write("status\tid\tfile\tline\tkind\twhat\toff\tin\ttext\tevidence\n")
        for site in sites:
            n = int(site["id"])
            test = depends.get(site["id"], "")
            reason = recorded_reason(site, rows)
            if test:
                status = "checked" if site["off"] == "none" else "depended"
            elif reason:
                status, test = "reason", reason
            elif n in reached:
                status = "unchecked" if site["off"] == "none" else "undepended"
            elif n in elsewhere:
                status = "other-lane"
            else:
                status = "unreached"
            counts[status] += 1
            out.write("\t".join([status, *(site[c] for c in (
                "id", "file", "line", "kind", "what", "off", "in", "text")),
                test]) + "\n")
    lines = [f"sites: {len(sites)}", f"tests: {len(tests)}, "
             f"{len(failing)} failing in the copy and left out"]
    lines += [f"  {tests[k][0]}" for k in failing]
    lines += [f"{status}: {count}" for status, count in sorted(counts.items())]
    lines += [f"{name}: {wall:.0f} s wall, {used:.0f} s CPU "
              f"({args.jobs} jobs)" for name, (wall, used) in timings.items()]
    (work / "summary.txt").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    print(probe_help(work))
    return 0


if __name__ == "__main__":
    sys.exit(main())
