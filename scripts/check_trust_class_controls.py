#!/usr/bin/env python3
"""Controls for the trust classes of scripts/trust_class.py (GitHub issue #1621).

Each case breaks one rule on a synthetic table and expects the refusal, so a
rule that stops firing fails here rather than letting a production file be
counted as test.
"""

import tempfile
from pathlib import Path

import measure_trusted_base as inventory
import trust_class
from pass_line import CaseCount, report_pass

CASES = CaseCount()

PROD = "kernel/kernel/syscall.tkb"
TEST = "kernel/kernel/probe_evidence.tkb"
HELPER = "kernel/lib/helper.tkb"


def table(text: str) -> trust_class.Table:
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "trust_class.tsv"
        path.write_text(text, encoding="ascii")
        result, problems = trust_class.read_table(path)
    if problems:
        raise SystemExit(f"control table refused: {problems}")
    return result


def problems(text: str, edges: set, exists=lambda name: True) -> list[str]:
    CASES.note()
    return trust_class.table_problems(table(text), edges, exists)


def expect(found: list[str], needle: str, case: str) -> None:
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a refusal naming {needle!r}, got {found}")


BASE = f"test\t{TEST}\tprobe\n"
HOOK = f"hook\t{PROD}\t{TEST}\tcounts\n"

if problems(BASE + HOOK, {(PROD, TEST)}):
    raise SystemExit("a hooked edge was refused")
expect(problems(BASE, {(PROD, TEST)}), f"{PROD} reaches test file {TEST}",
       "an undeclared production use of a test file")
# Classing a production module as test needs a hook per importer.
expect(problems(BASE + f"test\t{HELPER}\tmislabelled\n", {(PROD, HELPER)}),
       f"{PROD} reaches test file {HELPER}", "a production helper listed as test")
expect(problems(BASE + HOOK, set()), "no `use` or call", "a stale hook")
expect(problems(HOOK, {(PROD, TEST)}), "the target has no test row",
       "a hook to a file without a test row")
expect(problems(BASE + f"test\t{PROD}\tx\n" + HOOK, {(PROD, TEST)}),
       "the importer is test", "a hook from a test importer")
expect(problems(BASE, set(), exists=lambda name: False), "no longer exists",
       "a row for a deleted file")
expect(problems("test\tkernel/tests/a/fixture.tkb\tx\n", set()),
       "kernel/tests/ is test by its path", "a kernel/tests row")
if problems(BASE, {("kernel/tests/a/fixture.tkb", TEST)}):
    raise SystemExit("a kernel/tests importer of a test file was refused")

# `@` in a use path expands to each architecture.
with tempfile.TemporaryDirectory() as temporary:
    CASES.note()
    root = Path(temporary)
    (root / "kernel/init").mkdir(parents=True)
    (root / "kernel/init/a.tkb").write_text(
        'use "kernel/arch/@/kernel/x.tkb";\n// use "kernel/no.tkb";\n')
    edges = trust_class.use_edges(root)
    if edges != {("kernel/init/a.tkb", "kernel/arch/arm64/kernel/x.tkb")}:
        raise SystemExit(f"use_edges read {edges}")

# The lexical name rule (#1869): a new kernel file named like a probe, used
# from an image root through an intermediate, needs a row before any build.
with tempfile.TemporaryDirectory() as temporary:
    CASES.note()
    root = Path(temporary)
    root_file, middle = "kernel/platform/qemu/init.tkb", "kernel/kernel/process.tkb"
    planted = "kernel/arch/arm64/kernel/planted_resume_probe.tkb"
    for name, body in ((root_file, f'use "{middle}";\n'),
                       (middle, 'use "kernel/arch/@/kernel/planted_resume_probe.tkb";\n'),
                       (planted, ""), ("kernel/kernel/orphan_probe.tkb", "")):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(body)
    reached = trust_class.lexical_image_sources(trust_class.use_edges(root))
    if reached - set(trust_class.IMAGE_ROOTS) != {middle, planted}:
        raise SystemExit(f"lexical_image_sources reached {reached}")
    if trust_class.unnamed_test_files(table(""), reached) != [planted]:
        raise SystemExit("the lexical name rule missed a planted probe file")
    if trust_class.unnamed_test_files(table(f"test\t{planted}\tx\n"), reached):
        raise SystemExit("a test row did not satisfy the lexical name rule")

# The depfile side: image membership decides el0-test, names need rows.
with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)

    def depfile(name: str, sources: list[str]) -> Path:
        path = root / name / "deps.d"
        path.parent.mkdir(parents=True)
        path.write_text(f"x.o: {' '.join(sources)}\n")
        return path

    image = depfile("main.o.facts", [PROD, TEST, "kernel/init/test_driver.tkb"])
    el0 = depfile("payload.o.facts", ["kernel/arch/arm64/kernel/user_payload.tkb", PROD])
    rows = BASE + "test\tkernel/kernel/gone_probe.tkb\tx\n"
    CASES.note()
    by_class, found = inventory.class_sources([image], [el0], table(rows), lambda name: True)
    if (by_class["production"] != sorted([PROD, "kernel/init/test_driver.tkb"])
            or by_class["kernel-test"] != [TEST]
            or by_class["el0-test"] != ["kernel/arch/arm64/kernel/user_payload.tkb"]):
        raise SystemExit(f"class_sources classified {by_class}")
    expect(found, "kernel/init/test_driver.tkb: linked into a kernel image and named",
           "an image file named like a test without a row")
    expect(found, "gone_probe.tkb: a test row, but no kernel image compiles it",
           "a test row outside every image")
    CASES.note()
    rows = BASE + "production\tkernel/init/test_driver.tkb\tx\n"
    _, found = inventory.class_sources([image], [el0], table(rows), lambda name: True)
    if found:
        raise SystemExit(f"a production row did not satisfy the name rule: {found}")

# A call with no `use` (#1621: syscall.tkb into test_driver.tkb) is an edge.
with tempfile.TemporaryDirectory() as temporary:
    CASES.note()
    graph = Path(temporary) / "callgraph.tsv"
    graph.write_text(
        "# takibi call graph\n"
        "file\tline\tend_line\tname\tcallers\n"
        f"{TEST}\t1\t2\tprobe\tsyscall_entry@{PROD}:9,probe_self@{TEST}:4\n"
        f"{PROD}\t1\t2\tsyscall_entry\t-\n")
    edges = trust_class.call_edges(graph)
    if edges != {(PROD, TEST)}:
        raise SystemExit(f"call_edges read {edges}")
    expect(problems(BASE, edges), f"{PROD} reaches test file {TEST}",
           "a call into a test file without a use")

report_pass("trust-class-controls",
            f"{CASES.ran} trust-class scenario(s) refused or accepted as expected",
            cases=CASES.ran)
