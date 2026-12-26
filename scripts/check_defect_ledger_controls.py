#!/usr/bin/env python3
"""Controls for scripts/check_defect_ledger.py (#1655).

Each rule runs in process against a synthetic tree, so a planted defect is
the only difference between a pass and a fail. Commit messages are passed
in rather than read from git, so the closing-commit rule is tested without
a repository.
"""

import os
import pathlib
import subprocess
import sys
import tempfile

import check_defect_ledger as ledger
import defect_rebase
from control_patch import replace_once
from pass_line import CaseCount, report_pass

HEADER = "\t".join(ledger.COLUMNS) + "\n"
ROW1 = ("D0001\t2026-12-11\taudit\ttest\tkernel\tlock released before the "
        "store\tno test raced the store\tmodel check\thighest that fits\t"
        "#1700\tabc1234\t2026-12-11_1700:1\treviewed\t-\t-\n")
ROW2 = ("D0002\t2026-12-12\tissue+commit\treview\tcompiler\twidth rule "
        "missed\tnot recorded\ttest\tno type for it yet\t#1701\t-\t-\tsample\tother/test\t-\n")
GOOD = HEADER + ROW1 + ROW2
# D62 (#1658): a worker slip, a non-defect and a copy of D0001; none is counted.
EXCLUDED = (
    "D0003\t2026-12-13\taudit\ttest\tworker-slip\twrong flag\tcaught at once\t"
    "none\tprocedure slip\t#1702\t-\t2026-12-13_1702:1\treviewed\t-\t-\n"
    "D0004\t2026-12-13\taudit\treview\tnot-a-defect\tnone observed\tn/a\t"
    "none\tno defect\t#1702\t-\t2026-12-13_1702:2\treviewed\t-\t-\n"
    "D0005\t2026-12-13\taudit\ttest\tkernel\tsame lock order\tcarry-over\t"
    "model check\tsee D0001\t#1702\t-\t2026-12-13_1702:3\treviewed\t-\tD0001\n")
CASES = CaseCount()


# Every commit the synthetic rows cite, as the history would answer (#1710).
CITED = frozenset({"abc1234"})


def run(text, doc=None, messages=(), write_first=True, commit_files=None,
        reachable=CITED):
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "docs").mkdir()
        (root / ledger.TABLE).write_text(text, encoding="utf-8")
        if write_first:
            ledger.check(root, write=True, messages=[], commit_files={},
                         reachable=CITED)
        if doc is not None:
            (root / ledger.DOC).write_text(doc, encoding="ascii")
        return ledger.check(root, messages=list(messages),
                            commit_files=commit_files or {}, reachable=reachable)


def case(name, want, text=GOOD, **kw):
    CASES.note()
    _, problems = run(text, **kw)
    if not problems:
        return [f"{name}: the planted defect passed"]
    if not any(want in p for p in problems):
        return [f"{name}: reported {problems!r}, which does not name {want!r}"]
    return []


def cited_commit_failures():
    """GitHub issue #1710: a cited commit must be in the branch's history,
    and a clone that cannot say so fails unless its job names why."""
    failures = []
    failures += case("a cited commit outside the history",
                     "abc1234 is not in this branch's history", reachable=frozenset())
    CASES.note()
    if run(GOOD)[1]:
        failures.append("a cited commit in the history was refused")
    CASES.note()
    if run(HEADER + ROW2, reachable=frozenset())[1]:
        failures.append("a row citing - was refused")
    # The real history: this branch's own ledger base is an ancestor, and
    # #1554's pre-land hash 85e9257a2 (D2652 cited it) is not.
    CASES.note()
    real, why = ledger.git_reachable(ledger.ROOT, {ledger.LEDGER_BASE, "85e9257a2"})
    if real is None:
        if not os.environ.get(ledger.NO_HISTORY_ENV):
            failures.append(f"this clone cannot verify ({why}) and nothing said why")
    elif real != {ledger.LEDGER_BASE}:
        failures.append(f"history judged {sorted(real)} reachable, expected the base only")
    # A history-less clone (one commit, as relayout-fragility makes) fails,
    # unless the job sets the named reason; then the PASS line says so.
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        env = {k: v for k, v in os.environ.items() if k != ledger.NO_HISTORY_ENV}
        for args in (["init", "-q"], ["-c", "user.name=c", "-c", "user.email=c@x.invalid",
                                      "commit", "-q", "--allow-empty", "-m", "copy"]):
            subprocess.run(["git", *args], cwd=root, env=env, check=True,
                           capture_output=True)
        (root / "docs").mkdir()
        (root / ledger.TABLE).write_text(GOOD, encoding="utf-8")
        saved = os.environ.pop(ledger.NO_HISTORY_ENV, None)
        try:
            ledger.check(root, write=True, messages=[], commit_files={}, reachable=CITED)
            CASES.note()
            _, problems = ledger.check(root, messages=[], commit_files={})
            if not any("cannot verify the cited commits" in p for p in problems):
                failures.append(f"a history-less clone passed silently: {problems!r}")
            CASES.note()
            os.environ[ledger.NO_HISTORY_ENV] = "control"
            notes = []
            _, problems = ledger.check(root, messages=[], commit_files={}, notes=notes)
            if problems or not any("NOT verified" in n for n in notes):
                failures.append(f"the named opt-out was not honoured or not reported: "
                                f"{problems!r} {notes!r}")
        finally:
            os.environ.pop(ledger.NO_HISTORY_ENV, None)
            if saved is not None:
                os.environ[ledger.NO_HISTORY_ENV] = saved
    return failures


def main():
    failures = []
    CASES.note()
    rows, problems = ledger.check(ledger.ROOT)
    if problems or not rows:
        failures.append(f"the repository itself does not pass: {problems[:3]!r}")

    CASES.note()
    _, problems = run(GOOD, messages=[
        ("a" * 40, "Close #1700: fix\n\nFound-by: test\n"),
        ("b" * 40, "Close #1655: design\n\nFound-by: design\n")])
    if problems:
        failures.append(f"a well-formed tree was refused: {problems!r}")

    CASES.note()
    once = ledger.render(ledger.parse(GOOD)[0])
    if once != ledger.render(ledger.parse(GOOD)[0]) or "| 2026-12 |" not in once:
        failures.append("render is not deterministic or lost the month row")

    CASES.note()
    all_rows = ledger.parse(GOOD)[0]
    text = ledger.listing(ledger.select(all_rows))
    if any(f"## {r['id']} " not in text for r in all_rows):
        failures.append("the listing does not cover every row")
    if "issues/1700" not in text or "commit/abc1234" not in text:
        failures.append("the listing does not link issues and commits")
    CASES.note()
    picked = [r["id"] for r in ledger.select(all_rows, reviewed_only=True)]
    if picked != ["D0001", "D0002"] or [r["id"] for r in ledger.select(
            all_rows, issue=1701, cls="compiler", found_by="review",
            since="2026-12-12")] != ["D0002"]:
        failures.append(f"the listing filters chose the wrong rows: {picked!r}")
    CASES.note()
    real = ledger.parse((ledger.ROOT / ledger.TABLE).read_text(encoding="ascii"))[0]
    if ledger.listing(real).count("\n## D") != len(real):
        failures.append("the listing of the repository misses rows")
    CASES.note()
    with tempfile.TemporaryDirectory() as raw:
        saved = ledger.ROOT
        ledger.ROOT = pathlib.Path(raw)
        try:
            (ledger.ROOT / "docs").mkdir()
            (ledger.ROOT / ledger.TABLE).write_text(
                GOOD.replace("model check", "luck"), encoding="ascii")
            out = ledger.ROOT / "out.md"
            import contextlib, io
            with contextlib.redirect_stdout(io.StringIO()) as said:
                status = ledger.list_main(["--list", str(out)])
        finally:
            ledger.ROOT = saved
        if status == 0 or out.exists() or "rung 'luck'" not in said.getvalue():
            failures.append("the listing accepted a malformed row")

    failures += case("a stale DEFECTS.md", "is stale", doc="# old\n")
    failures += case("a missing DEFECTS.md", "is stale", write_first=False)
    failures += case("a defect-closing commit with no row", "no docs/defects.tsv row names #1702",
                     messages=[("c" * 40, "Fix #1702 race\n\nFound-by: qemu\n")])
    failures += case("a column too few", "columns", text=GOOD.replace("\t-\t-\tsample", "\t-\tsample"))
    failures += case("an id not after the previous one", "id 'D0001'", text=GOOD.replace("D0002", "D0001"))
    CASES.note()
    if ledger.parse(GOOD.replace("D0002", "D0005"))[1]:
        failures.append("a gap left by a removed row was refused; ids must stay stable")
    failures += case("dates out of order", "date order", text=GOOD.replace("2026-12-12", "2026-12-01"))
    failures += case("a non-date", "not a real date", text=GOOD.replace("2026-12-12", "2026-13-45"))
    failures += case("an unknown rung", "rung", text=GOOD.replace("model check", "luck"))
    failures += case("an unknown found_by", "found_by", text=GOOD.replace("\treview\t", "\tchance\t"))
    failures += case("design is not a defect", "design is not a defect",
                     text=GOOD.replace("\treview\t", "\tdesign\t"))
    failures += case("an audit row with no audit", "names no audit",
                     text=GOOD.replace("2026-12-11_1700:1", "-"))
    failures += case("an issue without #", "issues", text=GOOD.replace("#1701", "1701"))
    failures += case("an empty cell", "empty or padded", text=GOOD.replace("no type for it yet", ""))
    failures += case("non-ASCII text", "non-ASCII", text=GOOD.replace("width", "w\u00e9dth"))
    failures += case("a sample row without its keyword label", "auto_label",
                     text=GOOD.replace("other/test", "-"))
    failures += case("an unknown classified value", "classified",
                     text=GOOD.replace("\treviewed\t", "\tguessed\t"))
    failures += case("a moved header", "the header", text=replace_once(GOOD, "\trung\t", "\tlevel\t"))
    failures += case("a duplicate_of that is not an id", "duplicate_of",
                     text=GOOD + replace_once(EXCLUDED, "\tD0001\n", "\tfirst\n"))
    failures += case("a duplicate_of naming no earlier row", "earlier row",
                     text=GOOD + replace_once(EXCLUDED, "\tD0001\n", "\tD0009\n"))
    # #1905: D2735 named D2723 while D2731 already did (a copy of a copy).
    chain = ("D0006\t2026-12-13\taudit\ttest\tkernel\tsame again\tcarry-over\t"
             "model check\tsee D0001\t#1702\t-\t2026-12-13_1702:4\treviewed\t-\tD0005\n")
    failures += case("a duplicate_of naming a duplicate", "itself a duplicate",
                     text=GOOD + EXCLUDED + chain)
    # #1905: D2704 and D2705, two defects, both cited 2026-12-17_1841:7.
    shared = replace_once(ROW2, "\t-\t-\tsample\tother/test\t-\n",
                          "\t-\t2026-12-11_1700:1\tsample\tother/test\t-\n").replace(
                              "issue+commit", "audit")
    failures += case("two defects sharing an audit row", "already cited by D0001",
                     text=HEADER + ROW1 + shared)
    # GitHub issue #1895: a relog re-appended rows upstream already held, so
    # main carried later copies that differ only in id (and may differ in
    # date or the rewritten commit hashes). A copy must say duplicate_of.
    copy = ROW1.replace("D0001\t2026-12-11", "D0003\t2026-12-12").replace("abc1234", "def5678")
    failures += case("a repeated row without duplicate_of", "repeats D0001",
                     text=GOOD + copy, reachable=CITED | {"def5678"})
    CASES.note()
    if run(GOOD + copy[:-2] + "D0001\n", reachable=CITED | {"def5678"})[1]:
        failures.append("a repeated row marked duplicate_of was refused")
    # #1895: the relog drops a branch row that upstream already holds under
    # another id with remapped commits, and appends only the new one.
    CASES.note()
    base = [HEADER.rstrip("\n")]
    landed = ROW1.replace("D0001", "D0007").replace("abc1234", "fff0000").rstrip("\n")
    mine = base + [ROW1.rstrip("\n"), ROW2.rstrip("\n").replace("D0002", "D0003")]
    out, renamed, _ = defect_rebase.rebuild(base, mine, base + [landed], {})
    if [line.split("\t")[0] for line in out[1:]] != ["D0007", "D0008"] or \
            renamed.get("D0001") != "D0007":
        failures.append(f"the relog re-appended a landed row: {out[1:]}, {renamed}")
    CASES.note()
    out = defect_rebase.rebuild(base + [ROW1.rstrip("\n")], base, base + [ROW1.rstrip("\n")], {})[0]
    if out != base:
        failures.append(f"the relog restored a row the branch removed: {out[1:]}")
    # D3745: a renumbered row's duplicate_of follows the row it names.
    CASES.note()
    copy = ROW2.rstrip("\n").replace("D0002", "D0003")
    mine = base + [copy, "\t".join(["D0004"] + copy.split("\t")[1:-1] + ["D0003"])]
    out = defect_rebase.rebuild(base, mine, base + [landed], {})[0]
    if [line.split("\t")[-1] for line in out[2:]] != ["-", "D0008"]:
        failures.append(f"duplicate_of kept the id from before the relog: {out[1:]}")
    # GitHub issue #2566: so does an id in the text of the branch's own row,
    # but not one that names no renumbered row, nor any in upstream's rows.
    CASES.note()
    def naming(row, new_id, text):
        cells = row.rstrip("\n").split("\t")
        cells[0], cells[5] = new_id, text
        return "\t".join(cells)
    theirs = naming(ROW1, "D0003", "the rule of D0002, by another author").replace(":1\t", ":9\t")
    old = [naming(ROW2, "D0002", "first"), naming(ROW1, "D0003", "the rule of D0002, not D0001 (D0002)")]
    out, renamed, notes = defect_rebase.rebuild(
        base, base + old, base + [landed, theirs.replace("D0003", "D0008")], {})
    if [line.split("\t")[5] for line in out[2:]] != [
            "the rule of D0002, by another author", "first", "the rule of D0009, not D0001 (D0009)"] \
            or "D0010 root_cause D0002 -> D0009" not in notes:
        failures.append(f"an id in a row's text kept its number from before the relog: {out[1:]}, {notes}")
    # And the rewritten copy is still known as the landed row (#1895).
    CASES.note()
    again = defect_rebase.rebuild(base, base + old, out, {})
    if again[0] != out or again[1] != {"D0002": "D0009", "D0003": "D0010"}:
        failures.append(f"a landed row whose text a relog rewrote was appended again: {again[0][1:]}")
    CASES.note()
    if len({ledger.twin_key(dict(zip(ledger.COLUMNS, line.split("\t")))) for line in (old[1], out[-1])}) != 1:
        failures.append("the ledger check does not know a copy whose text a relog rewrote")
    # GitHub issue #2473: only an abbreviated hash is remapped. A word such as
    # a fixture's `a` is not one, though a rewritten commit begins with it.
    CASES.note()
    rewritten = {"abc1234" + "0" * 33: "3" * 40}
    out = defect_rebase.remap_commits("a,abc123,abc1234,N/A", rewritten)
    if out != "a,abc123,3333333,N/A":
        failures.append(f"the relog's commit remap: {out!r}")
    # GitHub issue #1673: a commits entry that changes only the ledger or
    # the space checkpoint is not a fix.
    checkpoint_only = {"abc1234": frozenset({"docs/SPACE_CHECKPOINT.json"})}
    failures += case("a checkpoint-only commit as the fix", "changes only the ledger",
                     commit_files=checkpoint_only)
    failures += case("a ledger-only commit as the fix", "changes only the ledger",
                     commit_files={"abc1234": frozenset({ledger.TABLE, ledger.DOC})})
    CASES.note()
    if run(GOOD, commit_files={"abc1234": frozenset({"kernel/a.tkb",
                                                     "docs/SPACE_CHECKPOINT.json"})})[1]:
        failures.append("a fix that also re-records the checkpoint was refused")
    rows = ledger.parse(GOOD)[0]
    CASES.note()
    if ledger.ledger_only_problems(rows, checkpoint_only, {"D0001": "why"}):
        failures.append("a reviewed checkpoint-only row was refused")
    CASES.note()
    if not ledger.ledger_only_problems(rows, {}, {"D0009": "why"}):
        failures.append("a stale LEDGER_ONLY_REVIEWED entry passed")
    # The git path: the #1655 backfill's 96e3db02d (a checkpoint refresh)
    # is read from this clone and refused, when the clone has it.
    CASES.note()
    real = ledger.git_commit_files(ledger.ROOT, {"96e3db02d", "283ba5622"})
    if "96e3db02d" in real and not ledger.ledger_only_problems(
            ledger.parse(GOOD.replace("abc1234", "96e3db02d"))[0], real):
        failures.append("the checkpoint refresh 96e3db02d was accepted as a fix")
    if "283ba5622" in real and ledger.ledger_only_problems(
            ledger.parse(GOOD.replace("abc1234", "283ba5622"))[0], real):
        failures.append("the #1644 fix 283ba5622 was refused")

    failures += cited_commit_failures()

    CASES.note()
    rows, problems = ledger.parse(GOOD + EXCLUDED)
    doc = ledger.render(rows)
    if problems or [r["id"] for r in ledger.counted(rows)] != ["D0001", "D0002"]:
        failures.append(f"excluded rows were counted: {problems!r}")
    elif ("| kernel | 1 |" not in doc or "| worker-slip | 0 |" not in doc
          or "| not-a-defect | 0 |" not in doc
          or "| 2026-12 | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 |" not in doc):
        failures.append("DEFECTS.md totals or trends count an excluded row")

    for failure in failures:
        print(f"ERROR\tdefect-ledger-controls: {failure}")
    if failures:
        print("FAIL defect-ledger controls")
        return 1
    report_pass("defect-ledger controls",
                "the repository and a well-formed tree pass, rendering is "
                "deterministic, and a stale or missing DEFECTS.md, an unrecorded "
                "defect-closing commit and each malformed-row shape are refused, a row repeating an earlier one is refused and the relog drops it (#1895); "
                "a cited commit outside the history is refused, and a clone "
                "without history fails unless its job names why (#1710)",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
