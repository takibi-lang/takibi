#!/usr/bin/env python3
"""Trust classes of the maintained kernel's sources (GitHub issue #1621).

Three classes, so that the trusted-base inventory can report the production
surface apart from test machinery:

- production: compiled into a kernel image (a `main*.o` depfile) and not
  listed below. This is the default, so forgetting a row overstates the
  production count; it never hides a production file.
- kernel-test: linked into the kernel image, but test machinery (boot
  probes, contention evidence, the test driver). Declared by a `test` row of
  scripts/trust_class.tsv with its reason. It is still in the image and still
  runs at EL1, so it stays inside the trusted base; it is reported apart, not
  excluded.
- el0-test: compiled only into objects other than a kernel image (the EL0
  test payload and probes, the fixture kernels under kernel/tests). Derived
  from the depfiles, not listed: a file that any kernel image's depfile
  names is never el0-test.

The control that keeps a production file from being classed kernel-test
quietly: every `use` of, or call into, a test file from a file that is neither a test file
nor under kernel/tests/ must be a `hook` row of the same table, naming the
importer, the test file and why production code reaches it. Listing a real
production module as test therefore needs a hook row for each of its
importers, which is visible in review; a hook row whose edge is gone is
refused, so the list cannot go stale.

`python3 scripts/check_trust_class.py` checks the table against the `use` edges
(lexical, no build needed); measure_trusted_base.py repeats the check over
the kernel images' call graphs, which also see calls without a `use`, and
only there refuses a stale hook. The name rule below (every kernel-image
file whose name says probe/evidence/fixture/test has a row) runs in both:
check_trust_class.py over the files `use`-reachable from the image roots
(#1869), measure_trusted_base.py over the depfiles. measure_trusted_base.py imports the readers and
`classify` for its report (`production` rows record the name rule's
exceptions such as exception_evidence.tkb, which is DDB and the crash
reporter).
"""

import re
import sys
from pathlib import Path
from source_scan import kernel_tree

REPO_ROOT = Path(__file__).resolve().parent.parent
TABLE = Path(__file__).resolve().parent / "trust_class.tsv"
ARCHES = ("arm64",)
TEST_TREE = "kernel/tests/"
# A kernel-image file named like this must have a test or production row.
TEST_NAME_RE = re.compile(r"(probe|evidence|fixture|test)")
# The kernel images' root sources (the Makefile's KERNEL_*_MAIN_TKB and
# KERNEL_*_PRODUCTION_TKB); the lexical name rule walks `use` edges from here.
IMAGE_ROOTS = tuple(f"kernel/platform/{platform}/{root}.tkb"
                    for platform in ("qemu", "rpi5")
                    for root in ("init", "production"))
USE_RE = re.compile(r'^use\s+"([^"]+\.tkb)"\s*;', re.MULTILINE)

PRODUCTION = "production"
KERNEL_TEST = "kernel-test"
EL0_TEST = "el0-test"


class Table:
    def __init__(self) -> None:
        self.test: dict[str, str] = {}
        self.production: dict[str, str] = {}
        self.hooks: dict[tuple[str, str], str] = {}


def read_table(path: Path = TABLE) -> tuple[Table, list[str]]:
    table, problems = Table(), []
    for number, line in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        where = f"{path.name}:{number}"
        if fields[0] in ("test", "production") and len(fields) == 3 and fields[2].strip():
            rows = table.test if fields[0] == "test" else table.production
            if fields[1] in table.test or fields[1] in table.production:
                problems.append(f"{where}: {fields[1]} has two rows")
            rows[fields[1]] = fields[2]
        elif fields[0] == "hook" and len(fields) == 4 and fields[3].strip():
            key = (fields[1], fields[2])
            if key in table.hooks:
                problems.append(f"{where}: hook {fields[1]} -> {fields[2]} twice")
            table.hooks[key] = fields[3]
        else:
            problems.append(f"{where}: a row is `test|production FILE REASON` "
                            "or `hook IMPORTER TEST_FILE REASON`, tab separated")
    return table, problems


def use_edges(root: Path = REPO_ROOT) -> set[tuple[str, str]]:
    """(importer, imported) for every `use` in kernel .tkb, `@` expanded."""
    edges = set()
    for path in kernel_tree(root, "*.tkb"):
        importer = path.relative_to(root).as_posix()
        for target in USE_RE.findall(path.read_text(encoding="utf-8")):
            for arch in ARCHES if "/@/" in target else ("",):
                edges.add((importer, target.replace("/@/", f"/{arch}/")))
    return edges


def lexical_image_sources(edges: set[tuple[str, str]],
                          roots=IMAGE_ROOTS) -> set[str]:
    """Files reached by `use` from a kernel image root (#1869).

    An approximation of the images' depfiles that needs no build, so that
    the name rule (unnamed_test_files) runs in langcheck; the depfile check
    in measure_trusted_base.py stays the exact one.
    """
    following: dict[str, set[str]] = {}
    for importer, target in edges:
        following.setdefault(importer, set()).add(target)
    reached, pending = set(roots), list(roots)
    while pending:
        for target in following.get(pending.pop(), ()):
            if target not in reached:
                reached.add(target)
                pending.append(target)
    return reached


def call_edges(callgraph: Path) -> set[tuple[str, str]]:
    """(caller file, callee file) from a build's --facts callgraph.tsv.

    Takibi resolves names across the whole compiled closure, so a file can
    call into a test file it never `use`s (#1621: syscall.tkb calls
    test_driver.tkb and secondary.tkb calls every contention probe that
    way). The call graph is the authoritative edge set; `use` edges are the
    lexical pre-check the fast gate can run without a build.
    """
    lines = callgraph.read_text(encoding="utf-8").splitlines()
    rows = [line.split("\t") for line in lines if not line.startswith("#")]
    if not rows or rows[0][:4] != ["file", "line", "end_line", "name"]:
        sys.exit(f"error: {callgraph} is not a takibi call graph")
    header = rows[0]
    file_at, callers_at = header.index("file"), header.index("callers")
    edges = set()
    for row in rows[1:]:
        if row[callers_at] == "-":
            continue
        for caller in row[callers_at].split(","):
            caller_file = caller.split("@", 1)[1].rsplit(":", 1)[0]
            if caller_file != row[file_at]:
                edges.add((caller_file, row[file_at]))
    return edges


def table_problems(table: Table, edges: set[tuple[str, str]], exists,
                   complete: bool = True) -> list[str]:
    """`complete` says `edges` holds every reference (use and call edges of
    a build); only then is a hook with no edge stale."""
    problems = []
    for name in sorted({**table.test, **table.production}):
        if not name.startswith("kernel/") or not name.endswith(".tkb"):
            problems.append(f"{name}: a classified file is a kernel .tkb")
        elif name.startswith(TEST_TREE):
            problems.append(f"{name}: kernel/tests/ is test by its path; no row")
        elif not exists(name):
            problems.append(f"{name}: has a row and no longer exists; delete the row")
    for importer, target in sorted(edges):
        if (target in table.test and importer not in table.test
                and not importer.startswith(TEST_TREE)
                and (importer, target) not in table.hooks):
            problems.append(
                f"{importer} reaches test file {target}: a production file "
                "that reaches test machinery (by `use` or by a call) is "
                "declared by a hook row with its reason, or it is test too")
    for (importer, target) in sorted(table.hooks):
        if target not in table.test:
            problems.append(f"hook {importer} -> {target}: the target has no test row")
        elif importer in table.test:
            problems.append(f"hook {importer} -> {target}: the importer is test; "
                            "delete the hook")
        elif complete and (importer, target) not in edges:
            problems.append(f"hook {importer} -> {target}: no `use` or call "
                            "in the build; delete the hook")
    return problems


def classify(name: str, table: Table, image_sources: set[str]) -> str:
    """The class of one compiled source; image_sources is the kernel images' union."""
    if name in image_sources:
        return KERNEL_TEST if name in table.test else PRODUCTION
    return EL0_TEST


def unnamed_test_files(table: Table, image_sources: set[str]) -> list[str]:
    """Kernel-image files named like test machinery that have no row."""
    return sorted(
        name for name in image_sources
        if TEST_NAME_RE.search(Path(name).name)
        and name not in table.test and name not in table.production)
