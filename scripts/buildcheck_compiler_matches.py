#!/usr/bin/env python3
"""The compiler's own catch-all arms and dropped types only fall (#2450).

Many rules of the compiler are a match on a type, an expression or the IR. An
arm `| _ -> false` answers for every form that the author did not name, and a
pattern `TypeVariant (name, _, _)` drops the types inside in silence.
scripts/compiler_match_ledger.tsv holds two counts for each file of lib/: these
arms, and these `_`. This check reads the .cmt files that dune writes, so it
sees the program after type checking and not its text: moving a function
inside a file or laying it out again changes nothing.

  - A count above the record is refused, with file and line.
  - A count below the record is refused too: `--renew` writes the lower one.
  - A file without a row is at zero, so a new file starts there.

An arm that is meant to take every form stays with its reason in its pattern,
and is not counted:

    | _ [@catch_all "only an array has elements"] -> None
    | (TypeRef _ | TypeRefMut _) [@catch_all "the target does not matter"] -> ...

The mark covers both kinds in that arm. One without a text, and one on an arm
that is not counted without it, are refused.

A count is a limit on growth, not a list of defects. What is counted, and what
is not seen, is in scripts/match_audit/match_audit.ml.

  usage: buildcheck_compiler_matches.py             check, then the controls
         buildcheck_compiler_matches.py --renew [--accept-growth]
         buildcheck_compiler_matches.py --list FILE  every finding in one file
         buildcheck_compiler_matches.py --order      what is left, in order

It needs `make build` first: the .cmt files must be those of this tree.
"""

import argparse
import collections
import fnmatch
import pathlib
import re
import subprocess
import sys
import tempfile

from control_patch import replace_once
from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
LEDGER = "scripts/compiler_match_ledger.tsv"
AUDIT = ROOT / "_build/default/scripts/match_audit/match_audit.exe"
OBJECTS = ROOT / "_build/default/lib/.takibi.objs/byte"
KINDS = ("catch-all", "dropped")
RENEW = "python3 scripts/buildcheck_compiler_matches.py --renew"

# The order in which the files go to zero. Small rule files come first: each
# is one change that a person can review, and a rule that forgets a form is
# what the issue is about. The IR passes follow, because the IR is young and
# closed. The two largest files are last and go function by function.
ORDER = (
    ("1. tables, registries and policies", (
        "byte_claim", "function_value", "*_registry", "*_policy", "cas_*", "dma_fixed_record",
        "publish_record", "io_span", "generic_scope", "range_obligation", "region_*",
        "interface_decl", "declared_type_resolver", "extern_call", "call_graph")),
    ("2. initialization and the proofs of record and pool code", (
        "init_*", "initializer_function", "*_prefix", "*_transfer", "*_constructor",
        "*_accessor", "owner_flow", "*_body", "*_range", "pop_finish", "activation_*",
        "record_init", "address_extent", "loan_inference")),
    ("3. the common IR", ("ir", "ir_*")),
    ("4. layout, generics and protection", (
        "type_layout", "monomorphize", "generic_variant", "global_protection",
        "projected_lock*", "protocol_decl")),
    ("5. every other file", ("*",)),
    ("6. code generation, then the checker's types and the checker", (
        "llvm_gen", "types", "type_inf")),
)

Finding = collections.namedtuple("Finding", "kind file line what reason")


class Failure(Exception):
    pass


def read_findings(cmts):
    """The findings of match_audit.exe, and the number of modules it read."""
    run = subprocess.run([AUDIT, *cmts], text=True, capture_output=True)
    if run.returncode:
        raise Failure(f"{AUDIT.name} failed: {run.stderr.strip()}")
    findings, modules = [], 0
    for line in run.stdout.splitlines():
        kind, file, number, what, reason = line.split("\t")
        if kind == "module":
            modules += 1
        else:
            findings.append(Finding(kind, file, int(number), what, reason))
    return findings, modules


def lib_cmts():
    """One .cmt for each source module of lib/: a module without one would
    leave the counts in silence."""
    if not AUDIT.exists():
        raise Failure(f"{AUDIT.relative_to(ROOT)} is missing; run `make build`")
    cmts = []
    for source in sorted((ROOT / "lib").glob("*.ml*")):
        if source.suffix not in (".ml", ".mly", ".mll"):
            continue
        cmt = OBJECTS / f"takibi__{source.stem[0].upper()}{source.stem[1:]}.cmt"
        if not cmt.exists():
            raise Failure(f"lib/{source.name} has no {cmt.relative_to(ROOT)}; run `make build`")
        cmts.append(cmt)
    return cmts


def read_ledger(text):
    """file -> [catch-all, dropped]. The two sides of an unresolved merge may
    both name a file; the larger count holds until --renew writes the real one."""
    rows = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith(("#", "<<<<<<<", "|||||||", "=======", ">>>>>>>")):
            continue
        fields = line.split("\t")
        if len(fields) != 3 or not all(re.fullmatch(r"\d+", f) for f in fields[1:]):
            raise Failure(f"{LEDGER}:{number}: not `file<TAB>catch-all<TAB>dropped`: {line!r}")
        counts = [int(f) for f in fields[1:]]
        rows[fields[0]] = [max(pair) for pair in zip(counts, rows.get(fields[0], (0, 0)))]
    return rows


def count(findings):
    counts = {}
    for finding in findings:
        if finding.kind in KINDS and not finding.reason:
            counts.setdefault(finding.file, [0, 0])[KINDS.index(finding.kind)] += 1
    return counts


def growth(counts, recorded):
    """(file, kind index, now, recorded) for each count above its record."""
    return [(file, i, now[i], recorded.get(file, (0, 0))[i])
            for file, now in sorted(counts.items()) for i in range(2)
            if now[i] > recorded.get(file, (0, 0))[i]]


def total(counts):
    return [sum(row[i] for row in counts.values()) for i in range(2)]


def verdict(findings, recorded, changed_lines=lambda file: None):
    """The refusals, as text. `changed_lines` narrows the arms to show."""
    errors = []
    counts = count(findings)
    for finding in findings:
        where = f"{finding.file}:{finding.line}"
        if finding.kind == "no-reason":
            errors.append(f"{where}: [@catch_all] without a reason; write [@catch_all \"why\"]")
        elif finding.kind == "unused":
            errors.append(f"{where}: [@catch_all] on an arm that is not counted; remove it")
    grown = growth(counts, recorded)
    for file, i, now, before in grown:
        kind = KINDS[i]
        mine = [f for f in findings if f.file == file and f.kind == kind and not f.reason]
        changed = changed_lines(file)
        shown = [f for f in mine if changed is None or f.line in changed] or mine
        errors.append(f"{file}: {now} {kind}, {before} recorded")
        errors += [f"  {f.file}:{f.line}: {kind} ({f.what})" for f in shown[:30]]
        if len(shown) > 30:
            errors.append(f"  and {len(shown) - 30} more: --list {file}")
    if grown:
        errors.append("name the forms, or state why the arm takes every one: "
                      "| _ [@catch_all \"why\"] -> ...")
        if all(now <= before for now, before in zip(total(counts), total(recorded))):
            errors.append("the sum over lib/ did not grow; if the code only moved from another "
                          f"file: {RENEW} --accept-growth")
        errors.append("after a join with a branch that was written before this check, or that "
                      f"moved code: {RENEW} --accept-growth, and name the files in the commit")
    for file, before in sorted(recorded.items()):
        now = counts.get(file, [0, 0])
        if any(n < b for n, b in zip(now, before)):
            errors.append(f"{file}: stale record: {now[0]} catch-all and {now[1]} dropped, "
                          f"{before[0]} and {before[1]} recorded; the count fell: {RENEW}")
        elif before == [0, 0]:
            errors.append(f"{file}: a file at zero has no row: {RENEW}")
    return errors


def lines_since_record(file):
    """The lines of `file` that differ from the commit that last wrote the
    ledger; None when git cannot say."""
    def git(*args):
        return subprocess.run(("git",) + args, cwd=ROOT, text=True, capture_output=True)
    base = git("log", "-1", "--format=%H", "--", LEDGER)
    if base.returncode or not base.stdout.strip():
        return None
    diff = git("diff", "-U0", base.stdout.strip(), "--", file)
    if diff.returncode:
        return None
    lines = set()
    for start, length in re.findall(r"^@@ -\S+ \+(\d+)(?:,(\d+))? @@", diff.stdout, re.M):
        lines.update(range(int(start), int(start) + int(length or 1)))
    return lines


def ledger_text(old, counts):
    head = [line for line in old.splitlines() if line.startswith("#")]
    rows = [f"{file}\t{now[0]}\t{now[1]}" for file, now in sorted(counts.items())]
    return "\n".join(head + rows) + "\n"


def renew(findings, accept_growth):
    path = ROOT / LEDGER
    old = path.read_text(encoding="utf-8")
    recorded, counts = read_ledger(old), count(findings)
    grown = growth(counts, recorded)
    if grown and not accept_growth:
        raise Failure("\n".join(verdict(findings, recorded, lines_since_record)))
    for file, i, now, before in grown:
        print(f"GROWTH {file}: {KINDS[i]} {before} -> {now}")
    path.write_text(ledger_text(old, counts), encoding="utf-8")
    before, now = total(recorded), total(counts)
    print(f"{LEDGER}: catch-all {before[0]} -> {now[0]}, dropped {before[1]} -> {now[1]}")


def print_order(counts):
    left = dict(counts)
    # Stage 5 takes what no other stage names.
    named = [p for _, patterns in ORDER for p in patterns if p != "*"]
    for title, patterns in ORDER:
        if patterns == ("*",):
            mine = [f for f in left if not any(
                fnmatch.fnmatch(pathlib.Path(f).stem, p) for p in named)]
        else:
            mine = [f for f in left if any(
                fnmatch.fnmatch(pathlib.Path(f).stem, p) for p in patterns)]
        rows = sorted((sum(left.pop(f)), f) for f in mine)
        print(f"{title}: {sum(n for n, _ in rows)} in {len(rows)} files")
        for n, file in rows:
            print(f"    {n:5} {file}")


# The controls compile altered copies of a real file at zero against the real
# modules, and give the result to the same verdict.
CONTROL = "lib/byte_claim.ml"
ARM = "    | TypeRef _ | TypeRefMut _ "
ARGS = "    | TypeVariant (name, _, args) -> variant seen name args"
PLANTS = {
    "catch_all_arm": (ARGS, ARGS + "\n    | _ when false -> none\n    | _ -> none"),
    "dropped_type_argument": (ARGS, "    | TypeVariant (name, _, _) -> variant seen name []"),
}


def controls():
    source = (ROOT / CONTROL).read_text(encoding="utf-8")
    texts = {"same": source}
    for name, (old, new) in PLANTS.items():
        texts[name] = replace_once(source, old, new)
    texts["laid_out_again"] = "\n\n" + source.replace("\n    | ", "\n\n      | ")
    # The same two arms with a reason, with an empty one, and a mark on an arm
    # that names everything.
    texts["reason"] = replace_once(
        source, ARGS, ARGS + "\n    | _ [@catch_all \"control\"] -> none")
    texts["no_reason"] = replace_once(
        source, ARGS, ARGS + "\n    | _ [@catch_all] -> none")
    texts["unused"] = replace_once(
        source, "    | TypeBool ->", "    | TypeBool [@catch_all \"control\"] ->")
    with tempfile.TemporaryDirectory() as folder:
        lib = pathlib.Path(folder) / "lib"
        lib.mkdir()
        for name, text in texts.items():
            (lib / f"{name}.ml").write_text(text, encoding="utf-8")
        run = subprocess.run(
            ["ocamlc", "-bin-annot", "-w", "-a", "-I", OBJECTS, "-open", "Takibi", "-c",
             *(f"lib/{name}.ml" for name in texts)],
            cwd=folder, text=True, capture_output=True)
        if run.returncode:
            raise Failure(f"a control does not compile:\n{run.stderr}")
        found = {name: read_findings([lib / f"{name}.cmt"])[0] for name in texts}

    def line_of(name, text):
        return texts[name][:texts[name].index(text)].count("\n") + 1

    def expect(name, recorded, *parts):
        errors = verdict(found[name], recorded)
        text = "\n".join(errors)
        if not parts and errors or not all(part in text for part in parts):
            raise Failure(f"control {name} with record {recorded}: expected "
                          f"{parts or 'no refusal'}, got:\n{text or 'no refusal'}")

    expect("same", {})
    expect("laid_out_again", {})
    # A new file has no row, so one arm is above its record.
    expect("catch_all_arm", {}, "lib/catch_all_arm.ml: 1 catch-all, 0 recorded",
           f"lib/catch_all_arm.ml:{line_of('catch_all_arm', '    | _ -> none')}: catch-all "
           "(Ast.type_expr)")
    expect("dropped_type_argument", {},
           "lib/dropped_type_argument.ml: 1 dropped, 0 recorded",
           f"lib/dropped_type_argument.ml:"
           f"{line_of('dropped_type_argument', '    | TypeVariant (name, _, _)')}: "
           "dropped (TypeVariant)")
    expect("catch_all_arm", {"lib/catch_all_arm.ml": [1, 0]})
    expect("catch_all_arm", {"lib/catch_all_arm.ml": [2, 0]}, "stale record: 1 catch-all")
    expect("same", {"lib/same.ml": [0, 1]}, "stale record: 0 catch-all and 0 dropped")
    expect("same", {"lib/same.ml": [0, 0]}, "a file at zero has no row")
    expect("reason", {})
    expect("no_reason", {}, "[@catch_all] without a reason", "1 catch-all, 0 recorded")
    expect("unused", {}, "on an arm that is not counted; remove it")
    # Both sides of a merge conflict: the larger count of each kind.
    joined = read_ledger("<<<<<<< ours\nlib/a.ml\t3\t1\n=======\nlib/a.ml\t2\t4\n>>>>>>> theirs\n")
    if joined != {"lib/a.ml": [3, 4]}:
        raise Failure(f"control join: {joined}")
    return 12


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--renew", action="store_true")
    parser.add_argument("--accept-growth", action="store_true")
    parser.add_argument("--list", metavar="FILE")
    parser.add_argument("--order", action="store_true")
    args = parser.parse_args()
    try:
        findings, modules = read_findings(lib_cmts())
        if args.list:
            for f in findings:
                if f.file == args.list:
                    print(f"{f.file}:{f.line}: {f.kind} ({f.what}) {f.reason}".rstrip())
            return 0
        if args.order:
            print_order(count(findings))
            return 0
        if args.renew:
            renew(findings, args.accept_growth)
            return 0
        text = (ROOT / LEDGER).read_text(encoding="utf-8")
        recorded = read_ledger(text)
        errors = verdict(findings, recorded, lines_since_record)
        if not errors and text != ledger_text(text, recorded):
            errors = [f"{LEDGER}: rows are not sorted, or a file has two: {RENEW}"]
        if errors:
            raise Failure("\n".join(errors))
        planted = controls()
    except Failure as failure:
        print(f"FAIL compiler-matches: {failure}", file=sys.stderr)
        return 1
    now = total(recorded)
    report_pass("compiler-matches",
                f"{modules} modules of lib/ hold {now[0]} catch-all arms and {now[1]} dropped "
                f"types in {len(recorded)} files, as recorded; {planted} controls",
                modules=modules, planted=planted)
    return 0


if __name__ == "__main__":
    sys.exit(main())
