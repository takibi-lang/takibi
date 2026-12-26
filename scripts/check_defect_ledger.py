#!/usr/bin/env python3
"""The defect ledger: docs/defects.tsv is well formed and docs/DEFECTS.md is current.

GitHub issue #1655. One row per defect, with its cause and the prevention
taken, so trends over time are visible. This check refuses:

- a malformed row (column count, id sequence, date, vocabulary, references);
- a docs/DEFECTS.md that is not exactly what the table generates
  (regenerate with `python3 scripts/check_defect_ledger.py --write`);
- an issue-closing commit after the ledger started (LEDGER_BASE) whose
  `Found-by:` names a defect channel (anything but `design`) while no row
  names the closed issue.

Category 3 of the defect-followup placement policy: it compares a tracked
table with commit messages and needs no Takibi syntax.

Controls: scripts/check_defect_ledger_controls.py.
"""

import collections
import datetime
import pathlib
import re
import os
import subprocess
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLE = "docs/defects.tsv"
DOC = "docs/DEFECTS.md"
# origin/main when the ledger was introduced; closing commits after it need rows.
LEDGER_BASE = "216d6065c"

COLUMNS = ["id", "date", "provenance", "found_by", "class", "root_cause",
           "why_missed", "rung", "why_not_higher", "issues", "commits", "audit",
           "classified", "auto_label", "duplicate_of"]
# auto: class and rung assigned by keyword in the one-time backfill.
# sample: an auto row in the seeded 50-row hand review; auto_label keeps the
# keyword answer ("class/rung", "?" for a rung not judgeable from public
# facts) so DEFECTS.md can state the agreement rate.
# reviewed: written or checked by hand.
CLASSIFIED = ["auto", "sample", "reviewed"]
AUTO_LABEL = re.compile(r"^(-|[a-z_]+/([a-z ]+|\?))$")
PROVENANCE = {
    "audit": "a row of a session audit's defect table (complete from 2026-10-11)",
    "issue+commit": "reconstructed from a closed issue's Found-by and its closing commit only",
    "intermittent": "a live row of docs/KNOWN_INTERMITTENTS.md (cause not yet known)",
    "wont-compile": "a defect class of docs/wont-compile, enforced by the compiler",
}
FOUND_BY = ["type-error", "compiler-lint", "runtime-check", "test", "qemu",
            "hardware", "review", "design"]
CLASSES = ["compiler", "kernel", "linux_user", "model", "test", "tooling",
           "docs", "hardware", "other", "worker-slip", "not-a-defect"]
# Maintainer decision D62 (#1658): every audit row is kept, but a slip in a
# worker's own procedure (a wrong flag, a guessed path, a stale artifact), a
# row that records no defect, and a later copy of a defect already in the
# ledger (duplicate_of names the first row) are left out of every total and
# trend table.
EXCLUDED_CLASSES = ["worker-slip", "not-a-defect"]
DUPLICATE_OF = re.compile(r"^(-|D\d{4})$")
# Strongest first, as AGENTS.md's prevention order prefers.
RUNGS = ["type system", "compiler lint", "model check", "build check", "test",
         "none"]
ISSUES = re.compile(r"^(-|#\d+(,#\d+)*)$")
COMMITS = re.compile(r"^(-|[0-9a-f]{7,40}(,[0-9a-f]{7,40})*)$")
AUDIT = re.compile(r"^(-|[0-9]{4}-[0-9]{2}-[0-9]{2}[A-Za-z0-9_.-]*:\d+)$")
CLOSING = re.compile(
    r"\b(?:[Cc]los(?:e|es|ed)|[Ff]ix(?:es|ed)?|[Rr]esolv(?:e|es|ed))\s+#(\d+)")
FOUND_BY_TRAILER = re.compile(r"^Found-by:\s*([a-z-]+)", re.M)


def parse(text):
    """Rows as dicts, and the problems found."""
    problems = []
    lines = text.split("\n")
    if not text.endswith("\n") or lines[-1] != "":
        problems.append(f"{TABLE} does not end in exactly one newline")
    lines = lines[:-1] if lines and lines[-1] == "" else lines
    if not lines or lines[0].split("\t") != COLUMNS:
        return [], [f"{TABLE}: the header is not {chr(9).join(COLUMNS)!r}"]
    rows, seen, audit_owner = [], {}, {}
    last_date = ""
    for number, line in enumerate(lines[1:], 2):
        where = f"{TABLE}:{number}"
        if not line.isascii():
            problems.append(f"{where}: non-ASCII text")
        cells = line.split("\t")
        if len(cells) != len(COLUMNS):
            problems.append(f"{where}: {len(cells)} columns, want {len(COLUMNS)}")
            continue
        row = dict(zip(COLUMNS, cells))
        for name, value in row.items():
            if value != value.strip() or not value:
                problems.append(f"{where}: empty or padded {name}")
        # Ids are stable references (commit messages, audits, issue comments
        # cite them), so a removed row leaves a gap and nothing is renumbered
        # (#1658); ids only have to increase.
        last_id = rows[-1]["id"] if rows else "D0000"
        if not re.match(r"^D\d{4}$", row["id"]) or row["id"] <= last_id:
            problems.append(f"{where}: id {row['id']!r} is not a D id after "
                            f"{last_id!r}")
            continue
        try:
            datetime.date.fromisoformat(row["date"])
        except ValueError:
            problems.append(f"{where}: date {row['date']!r} is not a real date")
        else:
            if row["date"] < last_date:
                problems.append(f"{where}: date {row['date']} is before the "
                                f"previous row's {last_date}; rows are in date order")
            last_date = row["date"]
        for name, allowed in (("provenance", PROVENANCE), ("found_by", FOUND_BY),
                              ("class", CLASSES), ("rung", RUNGS)):
            if row[name] not in allowed:
                problems.append(f"{where}: {name} {row[name]!r} is not one of "
                                f"{', '.join(allowed)}")
        for name, shape in (("issues", ISSUES), ("commits", COMMITS),
                            ("audit", AUDIT)):
            if not shape.match(row[name]):
                problems.append(f"{where}: {name} {row[name]!r} is not in the "
                                f"checked shape")
        if row["classified"] not in CLASSIFIED:
            problems.append(f"{where}: classified {row['classified']!r} is not "
                            f"one of {', '.join(CLASSIFIED)}")
        if not AUTO_LABEL.match(row["auto_label"]) or (
                (row["auto_label"] != "-") != (row["classified"] == "sample")):
            problems.append(f"{where}: auto_label {row['auto_label']!r} must be "
                            f"class/rung exactly on a sample row, else -")
        if row["provenance"] == "audit" and row["audit"] == "-":
            problems.append(f"{where}: an audit row names no audit")
        if row["provenance"] != "audit" and row["audit"] != "-":
            problems.append(f"{where}: a {row['provenance']} row names an audit")
        if row["found_by"] == "design" and row["provenance"] != "wont-compile":
            problems.append(f"{where}: found_by design is not a defect")
        dup = row["duplicate_of"]
        if not DUPLICATE_OF.match(dup):
            problems.append(f"{where}: duplicate_of {dup!r} is not - or a D id")
        elif dup != "-" and dup not in {r["id"] for r in rows}:
            problems.append(f"{where}: duplicate_of {dup} does not name an "
                            f"earlier row")
        elif dup != "-" and next(r for r in rows if r["id"] == dup)["duplicate_of"] != "-":
            # #1905: a copy names the first row, not another copy of it.
            problems.append(f"{where}: duplicate_of {dup} is itself a "
                            f"duplicate; name the first row")
        # #1905: an audit row is one defect, so two distinct defects cannot
        # cite the same audit reference; only a duplicate may share it.
        if dup == "-" and row["audit"] != "-":
            owner = audit_owner.get(row["audit"])
            if owner is not None:
                problems.append(f"{where}: audit {row['audit']} is already "
                                f"cited by {owner}; fix the reference or set "
                                f"duplicate_of")
            else:
                audit_owner[row["audit"]] = row["id"]
        if dup == "-":
            twin = seen.get(twin_key(row))
            if twin is not None:
                problems.append(f"{where}: repeats {twin} (every column but id, "
                                f"date and commits); remove it or set duplicate_of")
            else:
                seen[twin_key(row)] = row["id"]
        rows.append(row)
    return rows, problems


# Columns a relog may rewrite in a re-appended copy (#1895): the id is
# renumbered, the date raised to the row above, the commits remapped.
TWIN_IGNORED = ("id", "date", "commits", "duplicate_of")
NAMED_ID = re.compile(r"\bD\d{4}\b")


def twin_key(row):
    """What two rows share when one is a copy of the other (#1895). A relog
    also rewrites the ids that the text names (#2566)."""
    return tuple(NAMED_ID.sub("D#", row[name]) for name in COLUMNS if name not in TWIN_IGNORED)


def counted(rows):
    """The rows totals and trends count (D62): not excluded, not a copy."""
    return [r for r in rows if r["class"] not in EXCLUDED_CLASSES
            and r["duplicate_of"] == "-"]


def table(header, body):
    out = ["| " + " | ".join(header) + " |",
           "| " + " | ".join("---" for _ in header) + " |"]
    out += ["| " + " | ".join(str(c) for c in line) + " |" for line in body]
    return out


def crosstab(rows, key, values, by="month"):
    months = sorted({r["date"][:7] for r in rows})
    count = collections.Counter((r["date"][:7], r[key]) for r in rows)
    body = [[m] + [count[(m, v)] for v in values] +
            [sum(count[(m, v)] for v in values)] for m in months]
    return table([by] + values + ["total"], body)


def reliability(rows):
    sample = [r for r in rows if r["classified"] == "sample"]
    if not sample:
        return ["No hand-reviewed sample yet."]
    labels = [(r, r["auto_label"].split("/")) for r in sample]
    cls = sum(r["class"] == a[0] for r, a in labels)
    judged = [(r, a) for r, a in labels if a[1] != "?"]
    rung = sum(r["rung"] == a[1] for r, a in judged)
    counts = collections.Counter(r["classified"] for r in rows)
    return [
        f"{len(sample)} auto rows, drawn with a fixed seed, were checked by hand",
        "against their source (the audit row or the issue) and corrected in place",
        "(`classified` = `sample`, the keyword answer kept in `auto_label`):",
        "",
    ] + table(["column", "agreed", "judged", "agreement"], [
        ["class", cls, len(sample), f"{100 * cls // len(sample)}%"],
        ["rung", rung, len(judged), f"{100 * rung // max(len(judged), 1)}%"],
    ]) + [
        "",
        f"A rung is not judged when the public facts do not show it ({len(sample) - len(judged)} rows).",
        f"**The auto class and rung are unreliable**: {100 * cls // len(sample)}% and "
        f"{100 * rung // max(len(judged), 1)}% agreement on a sample of {len(sample)}.",
    ] + ([
        f"The other {counts['auto']} auto rows are uncorrected, so every total and",
        "trend table below that includes them is indicative only, and the cause",
        "column of an auto row is a coarse keyword category. The `reviewed only`",
        "column of each total counts just the rows checked by hand (`sample` and",
        "`reviewed`).",
    ] if counts["auto"] else [
        "Every other backfilled row has since been checked by hand against its",
        "source and corrected (#1658, `classified` = `reviewed`), so no total",
        "below rests on the keyword classification.",
    ])


def render(rows):
    """docs/DEFECTS.md, a pure function of the rows."""
    by_prov = collections.Counter(r["provenance"] for r in rows)
    any_auto = any(r["classified"] == "auto" for r in rows)
    spans = {}
    for r in rows:
        lo, hi = spans.get(r["provenance"], (r["date"], r["date"]))
        spans[r["provenance"]] = (min(lo, r["date"]), max(hi, r["date"]))
    out = [
        "# Defect ledger",
        "",
        "Generated from `docs/defects.tsv` by `python3 scripts/check_defect_ledger.py",
        "--write`; do not edit by hand. `make langcheck` refuses a stale copy.",
        "",
        "How to read individual defects: `make defects-md` writes one section per",
        "row, with issue and commit links, to `_build/defects.md` (not committed).",
        "Pass filters through `DEFECTS_ARGS`, for example",
        "`make defects-md DEFECTS_ARGS='--since 2026-12-01 --class kernel --reviewed-only'`;",
        "the others are `--found-by CHANNEL` and `--issue N`.",
        "",
        "One row per defect: when it was found, by which channel (the Found-by",
        "vocabulary of the github-workflow skill), its class, its root cause, why",
        "the tests missed it, and the strongest prevention rung taken. The",
        "defect-followup skill adds a row for every fixed defect; an issue-closing",
        "commit whose Found-by is not `design` must have a row naming its issue.",
        "",
        "## Coverage",
        "",
        "Each row records where it came from. The periods are not equally complete:",
        "",
    ]
    body = []
    for name, meaning in PROVENANCE.items():
        lo, hi = spans.get(name, ("-", "-"))
        body.append([f"`{name}`", by_prov[name], f"{lo} .. {hi}", meaning])
    out += table(["provenance", "rows", "dates", "meaning"], body)
    out += [
        "",
        "- Issues closed before 2026-08-27 carry no Found-by field, so the",
        "  ledger has nothing for them beyond the wont-compile classes.",
        "- Before 2026-10-11 there are no session audits: those months are",
        "  reconstructed from issues and closing commits only, so defects fixed",
        "  without an issue are missing and the cause columns are not recorded.",
        "- From 2026-10-11 to 2026-12-10 rows come from the audits' defect tables",
        "  (complete as far as each audit recorded its defects). Issues closed in",
        "  that period without an audit are reconstructed rows.",
    ] + ([
        "- Backfilled rows hold classified labels, not the audits' text: class,",
        "  cause and rung were assigned by keyword (`classified` = `auto`). Rows",
        "  added from 2026-12-11 on are written by hand (`reviewed`).",
    ] if any_auto else [
        "- Backfilled rows were first labelled by keyword; #1658 then checked",
        "  every one by hand against its audit row or issue and rewrote its",
        "  cause in a short public summary, never the audit's text",
        "  (`classified` = `reviewed`; `sample` rows keep the keyword answer).",
        "  Rows added from 2026-12-11 on are written by hand. Where the sources",
        "  are silent a row says \"evidence thin\" rather than guess.",
    ]) + [
        "- The backfilled rows were produced by `scripts/defect_ledger_backfill.py`",
        "  (one-time, re-runnable, not in any check lane). Its input is the",
        "  private session audits and the GitHub issue list; it writes only",
        "  labels, issue titles and ids, never audit text.",
        "",
        "### Reliability of the keyword classification",
        "",
    ] + reliability(rows) + [
        "",
        "## Excluded from counts",
        "",
        "Maintainer decision D62 (#1658): these rows stay in the table, but",
        "every total and trend below leaves them out.",
        "",
    ] + table(["reason", "rows"], [
        ["class `worker-slip` (a slip in a worker's own procedure)",
         sum(r["class"] == "worker-slip" for r in rows)],
        ["class `not-a-defect` (the row records no defect)",
         sum(r["class"] == "not-a-defect" for r in rows)],
        ["`duplicate_of` set (a later copy of an earlier row)",
         sum(r["duplicate_of"] != "-" and r["class"] not in EXCLUDED_CLASSES
             for r in rows)],
    ]) + [
        "",
        "## Totals",
        "",
    ]
    all_rows, rows = rows, counted(rows)
    for key, values, title in (("class", CLASSES, "Class"),
                               ("found_by", FOUND_BY, "Found by"),
                               ("rung", RUNGS, "Prevention rung")):
        count = collections.Counter(r[key] for r in rows)
        hand = collections.Counter(r[key] for r in rows if r["classified"] != "auto")
        out += [f"### {title}", ""]
        if any_auto:
            out += table([key, "counted rows (indicative)", "reviewed only"],
                         [[v, count[v], hand[v]] for v in values])
        else:
            out += table([key, "counted rows"], [[v, count[v]] for v in values])
        out.append("")
    out += ["## Trends by month (counted rows"
            + (", indicative only)" if any_auto else ")"), ""]
    for key, values, title in (("class", CLASSES, "Class"),
                               ("found_by", FOUND_BY, "Found by"),
                               ("rung", RUNGS, "Prevention rung")):
        out += [f"### {title}", ""]
        out += crosstab(rows, key, values)
        out.append("")
    out += ["## Root cause (rows written from 2026-12-11)", ""]
    recent = [r for r in all_rows if r["date"] >= "2026-12-11"]
    if recent:
        out += table(["id", "date", "class", "root cause", "rung", "issues"],
                     [[r["id"], r["date"], r["class"], r["root_cause"],
                       r["rung"], r["issues"]] for r in recent])
    else:
        out.append("None yet.")
    out.append("")
    return "\n".join(out)


def closing_problems(messages, rows):
    """Defect-closing commits (Found-by other than design) with no row."""
    named = {int(n) for r in rows for n in re.findall(r"#(\d+)", r["issues"])}
    problems = []
    for commit, message in messages:
        found = FOUND_BY_TRAILER.search(message)
        if not found or found.group(1) == "design":
            continue
        for issue in sorted({int(n) for n in CLOSING.findall(message)}):
            if issue not in named:
                problems.append(
                    f"commit {commit[:9]} closes #{issue} with Found-by: "
                    f"{found.group(1)}, and no {TABLE} row names #{issue}")
    return problems


# GitHub issue #1673: the backfill (#1655) named a space-checkpoint or
# ledger-only commit as a row's fix. A commits entry must change something
# beyond these files, unless the row is listed with why.
LEDGER_ONLY_FILES = {"docs/SPACE_CHECKPOINT.json", "docs/SPACE_REVIEW.md",
                     TABLE, DOC}
# row id -> why its commits column names a ledger/checkpoint-only commit.
LEDGER_ONLY_REVIEWED = {}


def ledger_only_problems(rows, files, reviewed=LEDGER_ONLY_REVIEWED):
    """`files` maps a named commit to the paths it changes; a commit it
    lacks (a shallow clone) is not judged."""
    problems = []
    for r in rows:
        for commit in r["commits"].split(","):
            changed = files.get(commit)
            if changed and changed <= LEDGER_ONLY_FILES and r["id"] not in reviewed:
                problems.append(
                    f"{r['id']}: commit {commit} changes only the ledger or space "
                    f"checkpoint, so it is not the defect's fix; name the fix "
                    f"commit, or - when it is unknown (#1673)")
    for row_id in sorted(set(reviewed) - {r["id"] for r in rows}):
        problems.append(f"LEDGER_ONLY_REVIEWED lists {row_id}, which is not a row: stale")
    return problems


def git_commit_files(root, commits):
    """commit (as the ledger spells it) -> the paths it changes, for each
    named commit present in this clone."""
    wanted = sorted(commits)
    found = subprocess.run(["git", "cat-file", "--batch-check"], cwd=root,
                           input="".join(f"{c}^{{commit}}\n" for c in wanted),
                           capture_output=True, text=True)
    full = {}
    for commit, line in zip(wanted, found.stdout.splitlines()):
        if not line.endswith("missing"):
            full[line.split()[0]] = commit
    if not full:
        return {}
    shown = subprocess.run(
        ["git", "show", "--format=%x01%H", "--name-only", *full],
        cwd=root, capture_output=True, text=True)
    out = {}
    for chunk in shown.stdout.split("\x01")[1:]:
        lines = [line for line in chunk.splitlines() if line]
        if lines and lines[0] in full:
            out[full[lines[0]]] = frozenset(lines[1:])
    return out


# GitHub issue #1710: a row's commits must be the commits that landed. A
# rebase at land time rewrites hashes, so a row written before the land can
# cite commits main never got (D2652 did, and passed). The check needs the
# history; a clone without it fails unless the job that made it says why in
# this variable. CI fetches the full history instead.
NO_HISTORY_ENV = "TAKIBI_DEFECT_LEDGER_NO_HISTORY"


def git_reachable(root, commits):
    """(cited spellings that are HEAD or its ancestors, None), or (None, why
    the history cannot answer)."""
    def git(*args, **kwargs):
        return subprocess.run(["git", *args], cwd=root, capture_output=True,
                              text=True, **kwargs)
    shallow = git("rev-parse", "--is-shallow-repository")
    if shallow.returncode != 0:
        return None, f"not a git checkout: {shallow.stderr.strip()}"
    if shallow.stdout.strip() == "true":
        return None, "a shallow clone"
    if git("merge-base", "--is-ancestor", LEDGER_BASE, "HEAD").returncode != 0:
        return None, f"a clone whose history lacks {LEDGER_BASE}, where the ledger began"
    wanted = sorted(commits)
    found = git("cat-file", "--batch-check",
                input="".join(f"{c}^{{commit}}\n" for c in wanted))
    ancestors = set(git("rev-list", "HEAD").stdout.split())
    reachable = set()
    for commit, line in zip(wanted, found.stdout.splitlines()):
        if not line.endswith("missing") and line.split()[0] in ancestors:
            reachable.add(commit)
    return reachable, None


def cited_problems(rows, reachable):
    """A cited commit that is not HEAD or its ancestor (#1710)."""
    return [f"{r['id']}: commit {commit} is not in this branch's history (a "
            f"hash from before a rebase?); cite the commit that landed, or - "
            f"when it is unknown (#1710)"
            for r in rows for commit in r["commits"].split(",")
            if commit != "-" and commit not in reachable]


def git_messages(root):
    # A shallow clone (CI's default depth 1) or a plain copy of the tree lacks
    # LEDGER_BASE; then every commit it does have is after the ledger began
    # or is checked anyway, so the rule reads them all.
    present = subprocess.run(
        ["git", "cat-file", "-e", f"{LEDGER_BASE}^{{commit}}"],
        cwd=root, capture_output=True, text=True).returncode == 0
    span = f"{LEDGER_BASE}..HEAD" if present else "HEAD"
    finished = subprocess.run(
        ["git", "log", "--format=%H%x00%B%x01", span],
        cwd=root, capture_output=True, text=True)
    if finished.returncode != 0:
        return None, finished.stderr.strip()
    out = []
    for chunk in finished.stdout.split("\x01"):
        chunk = chunk.strip("\n")
        if chunk:
            commit, _, message = chunk.partition("\x00")
            out.append((commit, message))
    return out, ""


def check(root, write=False, messages=None, commit_files=None, reachable=None,
          notes=None):
    root = pathlib.Path(root)
    rows, problems = parse((root / TABLE).read_text(encoding="ascii",
                                                    errors="replace"))
    if problems:
        return rows, problems
    text = render(rows)
    doc = root / DOC
    if write:
        doc.write_text(text, encoding="ascii")
    elif not doc.exists() or doc.read_text(encoding="ascii", errors="replace") != text:
        problems.append(f"{DOC} is stale: run python3 scripts/check_defect_ledger.py --write")
    if messages is None:
        messages, error = git_messages(root)
        if messages is None:
            problems.append(f"cannot read commits after {LEDGER_BASE}: {error}")
            messages = []
    problems += closing_problems(messages, rows)
    if commit_files is None:
        commit_files = git_commit_files(
            root, {c for r in rows for c in r["commits"].split(",") if c != "-"})
    problems += ledger_only_problems(rows, commit_files)
    cited = {c for r in rows for c in r["commits"].split(",") if c != "-"}
    if reachable is None:
        reachable, why = git_reachable(root, cited)
        if reachable is None:
            excuse = os.environ.get(NO_HISTORY_ENV, "").strip()
            if not excuse:
                problems.append(
                    f"cannot verify the cited commits: this is {why}. Fetch the "
                    f"full history, or have the job that made this clone set "
                    f"{NO_HISTORY_ENV} to the reason (#1710)")
            elif notes is not None:
                notes.append(f"cited commits NOT verified ({why}; "
                             f"{NO_HISTORY_ENV}={excuse})")
            reachable = cited
    problems += cited_problems(rows, reachable)
    return rows, problems


REPO_URL = "https://github.com/takibi-lang/takibi"


def select(rows, since=None, cls=None, found_by=None, issue=None,
           reviewed_only=False):
    """The rows a listing shows, in ledger order."""
    out = []
    for r in rows:
        if since and r["date"] < since:
            continue
        if cls and r["class"] != cls:
            continue
        if found_by and r["found_by"] != found_by:
            continue
        if issue is not None and f"#{issue}" not in r["issues"].split(","):
            continue
        if reviewed_only and r["classified"] == "auto":
            continue
        out.append(r)
    return out


def listing(rows):
    """A human-readable Markdown listing, one section per row (never committed)."""
    def links(value, kind):
        if value == "-":
            return "-"
        if kind == "issue":
            return ", ".join(f"[{v}]({REPO_URL}/issues/{v[1:]})" for v in value.split(","))
        return ", ".join(f"[`{v}`]({REPO_URL}/commit/{v})" for v in value.split(","))
    out = ["# Defects", "",
           f"Generated from `{TABLE}`; {len(rows)} row(s). Not committed.", ""]
    for r in rows:
        out += [f"## {r['id']} ({r['date']}, {r['class']})", "",
                f"- Found by: {r['found_by']}",
                f"- Root cause: {r['root_cause']}",
                f"- Why the tests missed it: {r['why_missed']}",
                f"- Prevention rung: {r['rung']} -- {r['why_not_higher']}",
                f"- Issues: {links(r['issues'], 'issue')}",
                f"- Commits: {links(r['commits'], 'commit')}",
                f"- Provenance: {r['provenance']}"
                + (f" (audit {r['audit']})" if r["audit"] != "-" else ""),
                f"- Classified: {r['classified']}"
                + (f" (keyword answer {r['auto_label']})" if r["auto_label"] != "-" else ""),
                f"- Duplicate of: {r['duplicate_of']}",
                ""]
    return "\n".join(out)


def list_main(argv):
    import argparse
    parser = argparse.ArgumentParser(prog="check_defect_ledger.py --list")
    parser.add_argument("--list", required=True, type=pathlib.Path, metavar="OUT")
    parser.add_argument("--since")
    parser.add_argument("--class", dest="cls", choices=CLASSES)
    parser.add_argument("--found-by", choices=FOUND_BY)
    parser.add_argument("--issue", type=int)
    parser.add_argument("--reviewed-only", action="store_true")
    o = parser.parse_args(argv)
    rows, problems = parse((ROOT / TABLE).read_text(encoding="ascii", errors="replace"))
    for problem in problems:
        print(f"ERROR\tdefect-ledger: {problem}")
    if problems:
        print("FAIL defect listing: the table is malformed")
        return 1
    chosen = select(rows, o.since, o.cls, o.found_by, o.issue, o.reviewed_only)
    o.list.parent.mkdir(parents=True, exist_ok=True)
    o.list.write_text(listing(chosen), encoding="ascii")
    print(f"wrote {o.list}: {len(chosen)} of {len(rows)} defect(s)")
    return 0


def main(argv):
    if any(a == "--list" or a.startswith("--list=") for a in argv):
        return list_main(argv)
    notes = []
    rows, problems = check(ROOT, write="--write" in argv, notes=notes)
    for problem in problems:
        print(f"ERROR\tdefect-ledger: {problem}")
    if problems:
        print("FAIL defect ledger")
        return 1
    report_pass("defect ledger",
                f"{len(rows)} rows are well formed, {DOC} is current, and every "
                f"defect-closing commit after {LEDGER_BASE} has a row"
                + ("; " + "; ".join(notes) if notes else
                   ", and every cited commit is in this branch's history"),
                rows=len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
