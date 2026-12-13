#!/usr/bin/env python3
"""Lexical controls for the trusted-base unsafe-block inventory."""

import io
import tempfile
from contextlib import redirect_stderr, redirect_stdout

import measure_trusted_base as inventory
from pathlib import Path

from measure_trusted_base import (
    lower_raw_deref_budget, raw_deref_problems, read_raw_deref_audit,
    read_raw_deref_budget, unsafe_blocks,
)

from pass_line import CaseCount, report_pass


# GitHub issue #526: a control asserts the number of scenarios it ran.
CASES = CaseCount()


def scan(source: str) -> list[tuple[int, str]]:
    CASES.note()
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "control.tkb"
        path.write_text(source, encoding="ascii")
        return unsafe_blocks(path)


fake_only = scan(
    "// unsafe { fake as *io u32 }\n"
    "/* unsafe { fake as *u8 } and a spare } */\n"
    "let text = \"unsafe { fake as *u8 }\\\" still text\";\n"
    "let open_brace: u8 = '{';\n"
    "let close_brace: u8 = '}';\n"
)
if fake_only:
    raise SystemExit(f"comment/literal-only control reported {len(fake_only)} sites")

real = scan(
    "fn controls() {\n"
    "  let first = unsafe { 1 as *u8 };\n"
    "  let second = unsafe /* trivia between keyword and brace */\n"
    "  {\n"
    "    let text = \"escaped quote \\\" and closing brace }\";\n"
    "    /* neither } nor unsafe { changes the real depth */\n"
    "    if (true) { let byte: u8 = '}'; }\n"
    "    2 as *u8\n"
    "  };\n"
    "}\n"
)
if [line for line, _ in real] != [2, 3]:
    raise SystemExit(f"real unsafe controls have wrong start lines: {real!r}")
if "2 as *u8" not in real[1][1]:
    raise SystemExit("comment/literal brace ended a real unsafe block early")

try:
    scan("fn broken() { let pointer = unsafe { 1 as *u8;\n")
except SystemExit as error:
    if "unterminated unsafe block" not in str(error):
        raise SystemExit(f"unterminated control had wrong diagnostic: {error}")
else:
    raise SystemExit("unterminated real unsafe block unexpectedly passed")

# GitHub issue #639: the raw-pointer dereference ratchet. Each way it can be
# loosened is planted and must be refused for its own reason, and the way it
# is lowered must never raise a number.
def ratchet(audit, budget, compiled, existing=None):
    CASES.note()
    rows = {name: (plain, io, "control") for name, (plain, io) in budget.items()}
    return raw_deref_problems(
        audit, rows, compiled,
        lambda name: name in (existing if existing is not None else budget))


def refused(name, problems, needle):
    if not any(needle in problem for problem in problems):
        raise SystemExit(f"ratchet control '{name}' was not refused for "
                         f"{needle!r}: {problems!r}")


both = {"a.src", "b.src"}
if ratchet({"a.src": [3, 0], "b.src": [0, 5]},
           {"a.src": (3, 0), "b.src": (0, 5)}, both):
    raise SystemExit("ratchet control: an exact match was refused")
refused("a file with no row",
        ratchet({"a.src": [1, 0], "new.src": [2, 0]}, {"a.src": (1, 0)},
                both, existing={"a.src", "new.src"}),
        "new.src: 2 plain and 0 io raw-pointer dereference site(s) and no row")
refused("a file over its budget",
        ratchet({"a.src": [4, 0]}, {"a.src": (3, 0)}, {"a.src"}),
        "a.src: 4 plain dereference site(s), over its budget of 3")
refused("an io dereference over its budget",
        ratchet({"a.src": [3, 6]}, {"a.src": (3, 5)}, {"a.src"}),
        "6 io dereference site(s), over its budget of 5")
refused("a file under its budget",
        ratchet({"a.src": [2, 0]}, {"a.src": (3, 0)}, {"a.src"}),
        "a.src: 2 plain dereference site(s), under its budget of 3")
refused("a compiled file that stopped dereferencing",
        ratchet({}, {"a.src": (3, 0)}, {"a.src"}),
        "0 plain dereference site(s), under its budget of 3")
refused("a row for a file that is gone",
        ratchet({}, {"gone.src": (1, 0)}, set(), existing=set()),
        "gone.src: has a row and no longer exists")
refused("a row of zero",
        ratchet({}, {"a.src": (0, 0)}, set()),
        "a.src: a row of zero")
if ratchet({"a.src": [3, 0]}, {"a.src": (3, 0), "other.src": (9, 0)},
           {"a.src"}):
    raise SystemExit("ratchet control: a file this target does not compile "
                     "was held to the target's audit")

with tempfile.TemporaryDirectory() as temporary:
    audit_file = Path(temporary) / "audit.tsv"
    audit_file.write_text(
        "file\tline\tcolumn\tfunction\tform\tpointer\n"
        "a.src\t1\t1\tf\tfield\tplain\n"
        "a.src\t2\t1\tf\tstore-index\taligned\n"
        "a.src\t3\t1\tf\tderef\tio\n", encoding="ascii")
    CASES.note()
    if read_raw_deref_audit(audit_file) != {"a.src": [2, 1]}:
        raise SystemExit("ratchet control: the audit was not read as "
                         "plain and aligned together, io apart")
    budget_file = Path(temporary) / "budget.tsv"
    budget_file.write_text(
        "# a comment\n"
        "a.src\t5\t2\ta reason\n"
        "b.src\t1\t0\ta second reason\n"
        "c.src\t4\t0\tnot compiled here\n", encoding="ascii")
    CASES.note()
    lowered = lower_raw_deref_budget(
        budget_file, {"a.src": [2, 1], "b.src": [9, 0]}, {"a.src", "b.src"})
    rows = read_raw_deref_budget(budget_file)
    if rows["a.src"][:2] != (2, 1):
        raise SystemExit(f"ratchet control: --lower left {rows['a.src']}")
    if rows["b.src"][:2] != (1, 0):
        raise SystemExit("ratchet control: --lower RAISED a budget")
    if rows["c.src"][:2] != (4, 0):
        raise SystemExit("ratchet control: --lower touched a file the "
                         "build did not compile")
    if len(lowered) != 1 or "a.src" not in lowered[0]:
        raise SystemExit(f"ratchet control: --lower reported {lowered!r}")
    if "# a comment" not in budget_file.read_text():
        raise SystemExit("ratchet control: --lower dropped a comment")
    CASES.note()
    lower_raw_deref_budget(budget_file, {}, {"b.src"})
    if "b.src" in read_raw_deref_budget(budget_file):
        raise SystemExit("ratchet control: --lower kept a row of zero")

# A valid compiled source with no raw accesses is still examined. An empty
# depfile is not evidence that the compiler examined any source at all.
with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    (root / "zero.tkb").write_text("// No raw dereferences.\n", encoding="ascii")
    audit_file = root / "audit.tsv"
    audit_file.write_text("file\tline\tcolumn\tfunction\tform\tpointer\n",
                          encoding="ascii")
    depfile = root / "zero.o.d"
    depfile.write_text(f"zero.o: {root / 'zero.tkb'}\n", encoding="ascii")
    budget_file = root / "budget.tsv"
    budget_file.write_text("# No budget row needed for zero sites.\n", encoding="ascii")
    old_root, old_budget = inventory.REPO_ROOT, inventory.RAW_DEREF_BUDGET
    inventory.REPO_ROOT, inventory.RAW_DEREF_BUDGET = root, budget_file
    try:
        CASES.note()
        output = io.StringIO()
        with redirect_stdout(output):
            status = inventory.check_raw_deref_main(
                ["el0", str(audit_file), str(depfile)])
        if status != 0 or "0 plain and 0 io" not in output.getvalue():
            raise SystemExit("a compiled zero-dereference payload was refused")
        depfile.write_text("zero.o:\n", encoding="ascii")
        CASES.note()
        error_output = io.StringIO()
        try:
            with redirect_stderr(error_output):
                inventory.check_raw_deref_main(["el0", str(audit_file), str(depfile)])
        except SystemExit as error:
            if error.code != 1 or "examined nothing" not in error_output.getvalue():
                raise SystemExit(f"empty depfile failed with wrong status/diagnostic: "
                                 f"{error}: {error_output.getvalue()}")
        else:
            raise SystemExit("an empty payload depfile reported PASS")
    finally:
        inventory.REPO_ROOT, inventory.RAW_DEREF_BUDGET = old_root, old_budget

# GitHub issue #1696: the production string-cast floor. A cast is found on
# its line; a comment, a bs literal, an EL0 `as *u8 as usize`, and a literal
# that merely holds the text are not casts.
CASES.note()
found = inventory.string_casts(
    'fn f() -> *u8 {\n    return "x" as *u8;\n}\n'
    'fn g() { log("a\\n"); write(bs"\\"as *u8"); svc("p" as *u8 as usize); raw(bs"q" as *u8); }\n'
    '// "y" as *u8 in a comment\n'
    'fn h() { log("b"  as  *u8); }\n')
if found != [2, 6]:
    raise SystemExit(f"string-cast control: expected lines [2, 6], got {found}")
with tempfile.TemporaryDirectory() as tmp:
    CASES.note()
    depfile = Path(tmp) / "empty.d"
    depfile.write_text("x.o:\n", encoding="ascii")
    with redirect_stdout(io.StringIO()) as output:
        status = inventory.check_string_casts_main(["qemu", str(depfile)])
    if status != 1 or "nothing was examined" not in output.getvalue():
        raise SystemExit("string-cast control: an empty depfile reported PASS")

report_pass(
    "trusted-base lexical controls",
    "verified; the raw-deref ratchet refuses a file with no row, over, under, "
    "gone or zero, is not held to another target's files, and --lower "
    "lowers, never raises and drops a zero row; a compiled zero-site "
    "payload passes but an empty depfile cannot report PASS; the production "
    "string-cast floor finds a literal cast to *u8 and nothing else, and "
    "cannot pass on an empty depfile",
    cases=CASES.ran)
