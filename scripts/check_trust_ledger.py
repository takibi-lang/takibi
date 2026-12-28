#!/usr/bin/env python3
"""The trust ledger: a dated series of the trusted base's counts (#986 slice 1).

`docs/TRUST_LEDGER.json` keeps one entry per checkpoint: the date, the HEAD
it measured, one count per category, and for every category whose count
changed since the previous entry the reason it changed. A count that fell
names the rule that retired it (one of RULES: header overlays, Place,
per_cpu, ...); a trust count that rose names the issue that accepted it.
That attribution is cheap at the moment a site leaves and expensive to
reconstruct later, which is why the series refuses an entry without it
(DECISIONS 2026-10-25, the Rust-comparison evidence).

Categories come from the ratchets that already exist, read from the tree so
the check needs no kernel build:

- the frame: kernel/RAW_MINT_FILES (file count and lines),
  kernel/DEVICE_SEMANTICS_FILES;
- raw dereference budget rows (scripts/raw_deref_budget.tsv, which
  `measure_trusted_base.py --check-raw-deref` holds to the compiler's audit);
- production `unsafe { }` blocks, handwritten assembly lines, `extern fn`;
- the per-CPU arrays still ordinary (check_per_cpu_arrays.py LISTED) and the
  per_cpu stores, raw `cpu_id()` calls (check_raw_cpu_id_sites.py);
- explicit `kernel_invariant_stop` call sites (#1031: containment, not trust
  removed, so a separate row);
- the frame API ratchet (buildcheck_frame_api.py RATCHET, #1018), when present;
- the production globals that no type protects and that are reached only
  inside `unsafe` (buildcheck_global_protection.py UNSAFE_FORM, which it holds
  to the compiler's --facts globals.tsv tables, #1012, #2138);
- the premises no ratchet of its own counts (#1157): build checks named in
  TRUSTED_BASE.md (scripts/trust_checks.tsv, each with its successor), TLA+
  review stamps in kernel/models/README.md, production static_asserts naming
  KERNEL_PREEMPTIBLE or the core count;
- generated raw dereference sites apart from kernel files;
- each second judge's disagreements that became defects
  (scripts/trust_judge_defects.tsv).

Build-measured categories (`--facts rawsites.tsv` per target and per mint
file, the same total without the probe-linked `*_evidence.tkb` files, each
judge's obligations) are recorded only by `--append --build-dir kernel/build`
and are not re-measured by the fast check. A build row is compared with the
last entry that has it, so an append without a build skips no attribution.
The allcheck prebuild separately checks for growth in measured raw-site
categories from the two normal kernel objects.

Modes:
  check_trust_ledger.py                 check the series and the tree, and
                                        refuse unattributed trust falls in the
                                        tree: langcheck's run, so a fall fails
                                        before land.sh does (#1702)
  check_trust_ledger.py --require-attributed-falls
                                        the same; land's precheck and the
                                        worker receipt name the flag
                                        (checked, #1643)
  check_trust_ledger.py --check-raw-sites DIR
                                        check growth after building both kernels
  check_trust_ledger.py --report [--build-dir DIR]
                                        every category, its count and its date
                                        (make trustedbasecheck)
  check_trust_ledger.py --append [--reason CAT=TEXT ...] [--build-dir DIR]
                                        append today's entry; without a build
                                        it refuses when a file of
                                        kernel/RAW_MINT_FILES changed since the
                                        last entry with raw-site rows (#2409)

The check refuses: an entry whose changed category has no reason; a fallen
trust count whose reason names no rule in RULES; a risen trust count whose
reason cites no issue; dates going backwards; and the tree above the last
entry in a trust category (or below it in a judge category), which is growth
the series has not attributed yet; and a script TRUSTED_BASE.md names with no
row in scripts/trust_checks.tsv, or a row with no such mention or no successor. A fall in the tree is allowed during
ordinary checks. Publication requires an attributed entry for the fall.
"""

import ast
import datetime
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, kernel_tree, narrow_files, policy_list, AUTHORITY_ENTRY, CALL_ENTRY, EXTERN_ENTRY

ROOT = Path(__file__).resolve().parent.parent
KERNEL = ROOT / "kernel"
LEDGER = ROOT / "docs" / "TRUST_LEDGER.json"

TRUST = "trust"   # should only fall; a rise needs an accepting issue
JUDGE = "judge"   # should only rise; a fall needs a reason

# category -> (kind, what it counts)
CATEGORIES = {
    "raw_mint_files": (TRUST, "files in kernel/RAW_MINT_FILES (the frame, #1017)"),
    "extern_call_files": (TRUST, "`extern <file>` entries of kernel/RAW_MINT_FILES, whose unsafe may only call an extern function (#2137)"),
    "unsafe_call_files": (TRUST, "`call <file>` entries of kernel/RAW_MINT_FILES, whose unsafe may only call an `unsafe fn` or a built-in that counts as one (#2137)"),
    "authority_mint_files": (TRUST, "`authority <file>` entries of kernel/RAW_MINT_FILES, whose unsafe may only make an authority (#2137)"),
    "frame_lines": (TRUST, "non-blank lines of the RAW_MINT_FILES files"),
    "device_semantics_files": (TRUST, "files in kernel/DEVICE_SEMANTICS_FILES"),
    "raw_deref_plain": (TRUST, "plain raw dereference budget, kernel files"),
    "raw_deref_io": (TRUST, "io raw dereference budget, kernel files"),
    "raw_deref_builtin_region": (TRUST, "raw dereference budget of <builtin region>"),
    "unsafe_blocks": (TRUST, "unsafe { } blocks in kernel .tkb outside kernel/tests"),
    "assembly_lines": (TRUST, "lines of handwritten kernel .S/.inc"),
    "extern_fns": (TRUST, "extern fn declarations in kernel .tkb"),
    "per_cpu_ordinary_arrays": (TRUST, "[T; KERNEL_MAX_CORES] globals left ordinary (check_per_cpu_arrays LISTED)"),
    "raw_cpu_id_calls": (TRUST, "raw cpu_id() calls outside the CpuHere mint (check_raw_cpu_id_sites)"),
    "invariant_stop_sites": (TRUST, "kernel_invariant_stop call sites outside kernel/tests (#1031; containment)"),
    "frame_api_ratchet": (TRUST, "buildcheck_frame_api.py RATCHET entries (#1018)"),
    "unprotected_globals": (TRUST, "production let mut globals whose type shows no protection (buildcheck_global_protection.py UNSAFE_FORM; until 2026-12-25 the rows of an allow-list, #1012)"),
    "trust_build_checks": (TRUST, "scripts TRUSTED_BASE.md names as carrying trust (scripts/trust_checks.tsv)"),
    "tla_review_stamps": (TRUST, "review stamps in kernel/models/README.md"),
    "static_assert_premises": (TRUST, "production static_asserts naming KERNEL_PREEMPTIBLE or the core count"),
    "raw_deref_generated": (TRUST, "raw dereference budget of generated <protocol ...> files"),
    "judge_defects_range": (JUDGE, "z3 over ranges: disagreements that became defects (#952)"),
    "judge_defects_init": (JUDGE, "z3 over init intervals: disagreements that became defects (#954)"),
    "judge_defects_region_overlay": (JUDGE, "z3 over regions and overlays: disagreements that became defects (#986 slice 2)"),
    "per_cpu_stores": (JUDGE, "per_cpu store globals (#704, #638)"),
    # Build-measured: recorded by --append --build-dir only.
    "raw_sites_qemu": (TRUST, "--facts rawsites.tsv total, QEMU main.o"),
    "raw_sites_rpi5": (TRUST, "--facts rawsites.tsv total, RPi5 main.o"),
    "raw_sites_production_qemu": (TRUST, "the same, without *_evidence.tkb: the production image apart from the probe-linked one (from the facts, #986 slice 6 owns a real image)"),
    "raw_sites_production_rpi5": (TRUST, "the same, RPi5"),
    "raw_sites_amd64": (TRUST, "--facts rawsites.tsv total, AMD64 boot image main.o (#2778)"),
    "raw_sites_production_amd64": (TRUST, "the same, without *_evidence.tkb"),
    "range_obligations_qemu": (JUDGE, "z3 range obligations emitted, QEMU main.o (#952)"),
    "judge_obligations_range": (JUDGE, "z3 over ranges: obligations checked, QEMU main.o (#952)"),
    "judge_obligations_init": (JUDGE, "z3 over init intervals: obligations checked, QEMU main.o (#954)"),
    "judge_obligations_region_overlay": (JUDGE, "z3 over regions and overlays: obligations checked, QEMU main.o (#986 slice 2)"),
}
BUILD_ONLY = {name for name in CATEGORIES
              if name.startswith(("raw_sites_", "range_obligations_", "judge_obligations_"))}
# One build row per mint file, named raw_sites_file:<path>.
PER_FILE = "raw_sites_file:"
# Before #1157 a build row was compared only with the entry just before it, so
# the 46 older entries let falls and rises cross a build-less gap unattributed
# (raw_sites_qemu 331 -> 312 at entry 15). The series is not rewritten; the
# comparison holds from the first entry #1157 appended.
BUILD_ROWS_COMPARED_FROM = 46
# Rows that add up to the ledger's total: discrete premises, not lines of code
# (the frame's and the assembly's lines) and not what the judges check.
NOT_IN_TOTAL = {"frame_lines", "assembly_lines", "raw_sites_qemu", "raw_sites_rpi5",
                "raw_sites_amd64", "raw_sites_production_qemu",
                "raw_sites_production_rpi5", "raw_sites_production_amd64"}
# The kernel images whose raw sites a build counts.
RAW_SITE_TARGETS = ("qemu", "rpi5", "amd64")

# The rules a fallen trust count may be attributed to (#986 comment of
# 2026-10-25). A new rule is added here with the issue that introduced it.
RULES = {
    "header overlays": "#637",
    "Place": "#637",
    "per_cpu": "#704",
    "built-in regions": "#672",
    "protocol declarations": "#720",
    "IoHandle": "#637",
    "checked indexing": "#637",
    "slot pool": "#981",
    "preempt_off": "#638",
    "AtomicWord": "#637",
    "value over stop": "#1031",
    "frame API": "#1018",
    "assembly is a leaf": "#1133",
    "typed protection": "#1012",
    "BootOnce": "#1013",
    "owned_by": "#1159",
    "stopped_read": "#1159",
    "Atomic(E)": "#1159",
    "SetOnce": "#1159",
    "StopCell": "#1159",
    "guarded_ref": "#1159",
    "TestDriverPhase": "#1462",
    "reference, not a raw pointer": "#2137",
    "typed system call": "#2137",
    "code removed": "dead code deleted with no replacement",
    "duplicates merged": "#1841: copies of the same code became one; the copy "
                         "that is left keeps its trusted site",
    "category split": "the sites moved to another category; none left the base",
    "counted again": "#1311: the same files, a count that ignores layout",
}

ISSUE = re.compile(r"#\d+")
PREMISE = re.compile(r"\bstatic_assert\s*\(\s*KERNEL_(?:PREEMPTIBLE|ACTIVE_CORES)\b")
STAMP = re.compile(r"`[0-9a-f]{12}`")
NAMED_SCRIPT = re.compile(r"\b((?:check|buildcheck|measure|run|lz4)_[a-z0-9_]+\.(?:py|sh))\b")
TRUST_CHECKS = ROOT / "scripts" / "trust_checks.tsv"
# The land precheck and the receipt a worker reports must run the same check
# (#1643: #1629's receipt passed a frame_lines fall that land refused).
RECEIPT_SOURCES = ("scripts/land.sh",
                   ".agents/skills/coordinate/references/territory-worker.md",
                   ".agents/skills/coordinate/SKILL.md")
RECEIPT_COMMAND = re.compile(r"python3 scripts/check_trust_ledger\.py((?: --[a-z-]+)*)")
JUDGE_DEFECTS = ROOT / "scripts" / "trust_judge_defects.tsv"


def tsv_rows(path):
    return [line.split("\t") for line in path.read_text().splitlines()
            if line.strip() and not line.startswith("#")]


def named_check_problems(document, rows):
    """A script TRUSTED_BASE.md names needs a row with a successor, and only
    such a script has one (#986 slice 3's rule, on the ledger's list)."""
    named = {m for m in NAMED_SCRIPT.findall(document)
             if (ROOT / "scripts" / m).exists()}
    listed = {row[0] for row in rows}
    problems = [f"TRUSTED_BASE.md names scripts/{name} with no row in "
                "scripts/trust_checks.tsv" for name in sorted(named - listed)]
    problems += [f"scripts/trust_checks.tsv lists {name}, which TRUSTED_BASE.md "
                 "does not name" for name in sorted(listed - named)]
    problems += [f"scripts/trust_checks.tsv: {row[0]} has no successor (or "
                 "'permanent')" for row in rows
                 if len(row) != 3 or not row[2].strip()]
    return problems


def mint_list(path):
    # A module-name entry stands for its root and members (#1660).
    return policy_list(path, KERNEL.parent)


def kernel_sources():
    return kernel_tree(KERNEL.parent, "*.tkb")


def production(path):
    return path.relative_to(KERNEL).parts[0] != "tests"


def literal_assignment(path, name):
    """The literal value assigned to top-level `name` in a Python file."""
    tree = ast.parse(path.read_text())
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
                isinstance(t, ast.Name) and t.id == name for t in node.targets):
            return node.value
    return None


def handwritten_assembly_lines(texts):
    """Lines of kernel assembly a person wrote. A build writes generated
    assembly into the source tree (exception_context_offsets.inc); it is the
    compiler's, and counting it made every built tree fail this check."""
    return sum(len(text.splitlines()) for relative, text in texts.items()
               if "build" not in Path(relative).parts
               and "GENERATED" not in text[:512])


def measure_tree():
    counts = {}
    mints = mint_list(KERNEL / "RAW_MINT_FILES")
    counts["raw_mint_files"] = len(mints)
    counts["extern_call_files"] = len(narrow_files(KERNEL / "RAW_MINT_FILES", EXTERN_ENTRY))
    counts["unsafe_call_files"] = len(narrow_files(KERNEL / "RAW_MINT_FILES", CALL_ENTRY))
    counts["authority_mint_files"] = len(narrow_files(KERNEL / "RAW_MINT_FILES", AUTHORITY_ENTRY))
    counts["frame_lines"] = sum(
        sum(1 for line in (ROOT / m).read_text().splitlines() if line.strip())
        for m in mints)
    counts["device_semantics_files"] = len(
        mint_list(KERNEL / "DEVICE_SEMANTICS_FILES"))

    plain = io = builtin = generated = 0
    for line in (ROOT / "scripts" / "raw_deref_budget.tsv").read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if fields[0] == "<builtin region>":
            builtin += int(fields[1]) + int(fields[2])
        elif fields[0].startswith("<protocol "):
            generated += int(fields[1]) + int(fields[2])
        else:
            plain += int(fields[1])
            io += int(fields[2])
    counts["raw_deref_plain"] = plain
    counts["raw_deref_io"] = io
    counts["raw_deref_builtin_region"] = builtin
    counts["raw_deref_generated"] = generated

    sources = {path: code_only(path.read_text()) for path in kernel_sources()}
    unsafe = re.compile(r"\bunsafe\s*\{")
    extern = re.compile(r"^\s*(?:pub\s+)?extern\s+fn\b", re.M)
    stop = re.compile(r"\bkernel_invariant_stop(?:_with_frame)?\s*\(")
    counts["unsafe_blocks"] = counts["extern_fns"] = 0
    counts["invariant_stop_sites"] = 0
    counts["static_assert_premises"] = 0
    for path, code in sources.items():
        if "extern" in code:
            counts["extern_fns"] += len(extern.findall(code))
        if production(path):
            counts["unsafe_blocks"] += len(unsafe.findall(code))
            counts["static_assert_premises"] += len(PREMISE.findall(code))
            counts["invariant_stop_sites"] += sum(
                1 for m in stop.finditer(code)
                if not code[max(0, m.start() - 10):m.start()].rstrip().endswith("fn"))
    counts["assembly_lines"] = handwritten_assembly_lines({
        str(p.relative_to(KERNEL)): p.read_text()
        for p in sorted(list(kernel_tree(KERNEL.parent, "*.S")) + list(kernel_tree(KERNEL.parent, "*.inc")))})

    sys.path.insert(0, str(ROOT / "scripts"))
    import check_per_cpu_arrays as per_cpu
    import check_raw_cpu_id_sites as cpu_id
    found, stores = per_cpu.scan_code({
        str(path.relative_to(ROOT)): code for path, code in sources.items()})
    counts["per_cpu_ordinary_arrays"] = len(per_cpu.LISTED)
    counts["per_cpu_stores"] = sum(1 for e in found.values() if e in stores)
    counts["raw_cpu_id_calls"] = sum(
        n for n, kind, _ in cpu_id.LISTED.values() if kind != cpu_id.MINT) + sum(
        n for n, _ in cpu_id.REVIEWED_SITES.values())

    counts["trust_build_checks"] = len(tsv_rows(TRUST_CHECKS))
    counts["tla_review_stamps"] = len(STAMP.findall(
        (KERNEL / "models" / "README.md").read_text()))
    judges = [row[0] for row in tsv_rows(JUDGE_DEFECTS)]
    for judge in ("range", "init", "region_overlay"):
        counts[f"judge_defects_{judge}"] = judges.count(judge)

    counts["unprotected_globals"] = len(literal_assignment(
        ROOT / "scripts" / "buildcheck_global_protection.py", "UNSAFE_FORM").elts)

    frame_api = ROOT / "scripts" / "buildcheck_frame_api.py"
    if frame_api.exists():
        value = literal_assignment(frame_api, "RATCHET")
        if isinstance(value, (ast.Dict, ast.Set, ast.List, ast.Tuple)):
            counts["frame_api_ratchet"] = len(
                value.keys if isinstance(value, ast.Dict) else value.elts)
    return counts


def measure_raw_sites(build_dir, *, required):
    counts = {}
    mints = set(mint_list(KERNEL / "RAW_MINT_FILES"))
    for target in RAW_SITE_TARGETS:
        tsv = build_dir / target / "main.o.facts" / "rawsites.tsv"
        try:
            text = tsv.read_text()
        except FileNotFoundError:
            if required:
                raise
            continue
        counts.update(raw_site_counts(target, text, mints))
    return counts


def measure_build(build_dir):
    counts = measure_raw_sites(build_dir, required=False)
    obligations = build_dir / "qemu" / "main.o.facts" / "rangeobl"
    if obligations.is_dir():
        files = list(obligations.glob("*.smt2"))
        counts["range_obligations_qemu"] = len(files)
        counts.update(judge_obligation_counts(f.read_text() for f in files))
    return counts


def raw_site_counts(target, text, mints):
    """rawsites.tsv is `count<TAB>file`, its path as the compiler was given it."""
    total = production = 0
    per_mint = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        count, path = line.split("\t")[:2]
        # The first: kernel/arch/arm64/kernel/ holds a second such component.
        marker = path.find("/kernel/")
        relative = path[marker + 1:] if marker >= 0 else path
        total += int(count)
        if not relative.endswith("_evidence.tkb"):
            production += int(count)
        if relative in mints and int(count):
            per_mint[f"{PER_FILE}{target}:{relative}"] = int(count)
    return {f"raw_sites_{target}": total,
            f"raw_sites_production_{target}": production, **per_mint}


def judge_obligation_counts(texts):
    """One count per judge, read from each obligation's own header and rule."""
    counts = {"judge_obligations_range": 0, "judge_obligations_init": 0,
              "judge_obligations_region_overlay": 0}
    for text in texts:
        rule = re.search(r"^; rule: (\S+)", text, re.M)
        name = rule.group(1) if rule else ""
        if name in ("region", "overlay", "offset-value") \
                or name.startswith("size-"):
            counts["judge_obligations_region_overlay"] += 1
        elif text.startswith("; takibi-init-obligation"):
            counts["judge_obligations_init"] += 1
        else:
            counts["judge_obligations_range"] += 1
    return counts


def is_build_row(category):
    return category in BUILD_ONLY or category.startswith(PER_FILE)


def category_kind(category):
    if category.startswith(PER_FILE):
        return TRUST
    return CATEGORIES[category][0] if category in CATEGORIES else None


def last_recorded(series, index, category):
    for entry in reversed(series[:index]):
        if category in entry["counts"]:
            return entry["counts"][category]
    return None


def mint_digests():
    """What each mint file held when an entry was measured from a build."""
    return {path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest()[:12]
            for path in sorted(mint_list(KERNEL / "RAW_MINT_FILES"))}


def has_raw_sites(counts):
    """A recorded entry with raw-site rows. Entries before #2778 have none of
    AMD64."""
    return "raw_sites_qemu" in counts and "raw_sites_rpi5" in counts


def measured_every_image(counts):
    return all(f"raw_sites_{target}" in counts for target in RAW_SITE_TARGETS)


def files_changed_since(head):
    """The files that differ from commit `head`, or None when it is not here."""
    diff = subprocess.run(["git", "diff", "--name-only", head, "--"], cwd=ROOT,
                          capture_output=True, text=True)
    return None if diff.returncode else set(diff.stdout.splitlines())


def unbuilt_mint_problems(series, counts, digests, changed_since=files_changed_since):
    """GitHub issue #2409: the raw sites of a changed mint file can have grown,
    and only a build counts them. Without this the first check to see it was
    the land's --check-raw-sites. An entry before #2409 has no digests, so its
    commit answers; a commit that a rebase replaced leaves every file open."""
    if measured_every_image(counts):
        return []
    last = next((e for e in reversed(series) if has_raw_sites(e["counts"])), None)
    if last is None:
        return []
    if "mint_files" in last:
        changed = [path for path in digests if last["mint_files"].get(path) != digests[path]]
    else:
        names = changed_since(last["head"])
        changed = [path for path in digests if names is None or path in names]
    if not changed:
        return []
    return [f"{path} is in kernel/RAW_MINT_FILES and differs from the last entry with "
            f"raw-site rows ({last['date']}, {last['head']})" for path in changed] + [
        "its raw sites are counted only from a build: run `make kernelbuild`, then "
        "--append with --build-dir kernel/build"]


def stale_raw_site_problems(build_dir, paths):
    """Facts older than a mint file that the kernel compiles measure the file
    as it was."""
    problems = []
    for target in RAW_SITE_TARGETS:
        tsv = build_dir / target / "main.o.facts" / "rawsites.tsv"
        if not tsv.exists():
            problems.append(f"{tsv} is missing; run `make kernelbuild`")
            continue
        used = (tsv.parent / "deps.d").read_text().split()
        problems += [f"{path} is newer than {tsv}; run `make kernelbuild`"
                     for path in paths if path in used
                     and (ROOT / path).stat().st_mtime > tsv.stat().st_mtime]
    return problems


def raw_site_growth_problems(series, counts):
    problems = []
    for category, current in sorted(counts.items()):
        recorded = last_recorded(series, len(series), category)
        if recorded is not None and current > recorded:
            problems.append(f"{category} grew from {recorded} to {current}; "
                            "append the built measurement and its reason")
    return problems


def series_problems(series):
    problems = []
    if not series:
        return ["the ledger has no entry"]
    for index, entry in enumerate(series):
        where = f"entry {index} ({entry.get('date')}, {entry.get('head')})"
        for key in ("date", "head", "counts", "changes"):
            if key not in entry:
                problems.append(f"{where}: missing '{key}'")
        if problems:
            continue
        for category in entry["counts"]:
            if category not in CATEGORIES and not category.startswith(PER_FILE):
                problems.append(f"{where}: unknown category '{category}'")
        if index == 0:
            continue
        before = series[index - 1]
        if entry["date"] < before["date"]:
            problems.append(f"{where}: date goes backwards from {before['date']}")
        for category in sorted(set(entry["counts"]) | set(before["counts"])):
            old = before["counts"].get(category)
            new = entry["counts"].get(category)
            if is_build_row(category):
                if new is None:
                    continue  # an append without a build
                old = last_recorded(series, index, category)
                if index < BUILD_ROWS_COMPARED_FROM:
                    continue
            if old == new or category_kind(category) is None:
                continue
            if old is None or new is None:
                if is_build_row(category):
                    continue  # first recorded here
                reason = entry["changes"].get(category, "")
                if not reason.strip():
                    problems.append(f"{where}: {category} appeared or vanished "
                                    "with no reason")
                continue
            reason = entry["changes"].get(category, "")
            kind = category_kind(category)
            shrank = new < old
            if not reason.strip():
                problems.append(f"{where}: {category} {old} -> {new} has no reason")
            elif kind == TRUST and shrank and not any(
                    reason.startswith(rule) for rule in RULES):
                problems.append(f"{where}: {category} {old} -> {new} fell but "
                                f"'{reason}' names no rule in RULES")
            elif (kind == TRUST) != shrank and not ISSUE.search(reason):
                problems.append(f"{where}: {category} {old} -> {new} grew the "
                                f"trusted base (or shrank a judge) but '{reason}' "
                                "cites no issue")
    return problems


def tree_problems(last, tree, *, require_attributed_falls=False):
    problems = []
    for category, now in sorted(tree.items()):
        recorded = last["counts"].get(category)
        if recorded is None:
            # A category whose source appeared after the last entry (the
            # frame API ratchet before #1018 lands) is held by its own
            # ratchet until the next append records it.
            continue
        kind = CATEGORIES[category][0]
        trust_fall = kind == TRUST and now < recorded
        wrong_direction = (kind == TRUST and now > recorded) or (kind == JUDGE and now < recorded)
        if wrong_direction or (require_attributed_falls and trust_fall):
            reason = "RULE: ..." if trust_fall else "#NNN ..."
            problems.append(f"{category} is {now} in the tree against {recorded} "
                            f"in the last entry ({last['date']}): append an entry "
                            f"with --reason {category}='{reason}'")
    return problems


def strict_flag(argv):
    return argv == ["--require-attributed-falls"]


def falls_required(argv):
    """Whether a check run with `argv` refuses an unattributed trust fall:
    the flag's, and the bare run langcheck makes (#1702)."""
    return strict_flag(argv) or not argv


def receipt_problems(sources):
    """Each source must name the tree check only in its strict form."""
    problems = []
    for name, text in sources.items():
        gates = [args for args in (m.group(1).split() for m in RECEIPT_COMMAND.finditer(text))
                 if not args or strict_flag(args)]
        if not gates:
            problems.append(f"{name} names no check_trust_ledger.py receipt")
        if not all(strict_flag(args) for args in gates):
            problems.append(f"{name} runs check_trust_ledger.py without "
                            "--require-attributed-falls, which land requires")
    return problems


def premise_total(counts):
    return sum(count for name, count in counts.items()
               if category_kind(name) == TRUST and name not in NOT_IN_TOTAL
               and not name.startswith(PER_FILE))


def report(args):
    """Every category with a count and the date it was last recorded."""
    build_dir = Path(args[1]) if args[:1] == ["--build-dir"] else None
    series = json.loads(LEDGER.read_text())["series"]
    now = measure_tree()
    if build_dir is not None:
        now.update(measure_build(build_dir))
    print(f"Trust ledger: {len(series)} entries, last {series[-1]['date']} "
          f"at {series[-1]['head']}")
    names = list(CATEGORIES) + sorted(n for n in now if n.startswith(PER_FILE))
    for name in names:
        date, recorded = "never", None
        for entry in reversed(series):
            if name in entry["counts"]:
                date, recorded = entry["date"], entry["counts"][name]
                break
        moved = "" if now.get(name) == recorded or name not in now or recorded is None else f" (recorded {recorded})"
        shown = now.get(name, recorded)
        print(f"  {name:36} {category_kind(name):5} {shown!s:>7}  {date}{moved}")
    print(f"  {'total premises (DECISIONS 2026-10-13)':42} {premise_total(now):>7}  now, "
          f"{premise_total(series[-1]['counts'])} at the last entry")
    for row in tsv_rows(TRUST_CHECKS):
        print(f"  build check {row[0]}: {row[2]}")


def controls():
    """The check must refuse the shapes it exists to catch."""
    base = {"date": "2026-10-25", "head": "a", "changes": {"*": "first entry"},
            "counts": {"raw_mint_files": 16, "per_cpu_stores": 3}}

    def entry(counts, changes, date="2026-10-26"):
        return {"date": date, "head": "b", "counts": counts, "changes": changes}

    good = [base, entry({"raw_mint_files": 15, "per_cpu_stores": 4},
                        {"raw_mint_files": "IoHandle: mmio left the list",
                         "per_cpu_stores": "per_cpu: #638"}),
            entry({"raw_mint_files": 14, "per_cpu_stores": 4},
                  {"raw_mint_files": "duplicates merged: two copies became one"})]
    if series_problems(good):
        sys.exit(f"ERROR trust-ledger: control: a good series was refused: "
                 f"{series_problems(good)}")
    cases = {
        "unattributed fall": [base, entry({"raw_mint_files": 15, "per_cpu_stores": 3}, {})],
        "fall naming no rule": [base, entry({"raw_mint_files": 15, "per_cpu_stores": 3},
                                            {"raw_mint_files": "it got better"})],
        "growth citing no issue": [base, entry({"raw_mint_files": 17, "per_cpu_stores": 3},
                                               {"raw_mint_files": "needed it"})],
        "judge fall citing no issue": [base, entry({"raw_mint_files": 16, "per_cpu_stores": 2},
                                                   {"per_cpu_stores": "moved"})],
        "date backwards": [base, entry(dict(base["counts"]), {}, date="2026-10-01")],
        "unknown category": [base, entry(dict(base["counts"], bogus=1), {})],
        "empty series": [],
    }
    for label, series in cases.items():
        if not series_problems(series):
            sys.exit(f"ERROR trust-ledger: control '{label}' was not refused")
    if not tree_problems(base, {"raw_mint_files": 17, "per_cpu_stores": 3}):
        sys.exit("ERROR trust-ledger: control 'tree above the last entry' was not refused")
    if not tree_problems(base, {"raw_mint_files": 16, "per_cpu_stores": 2}):
        sys.exit("ERROR trust-ledger: control 'judge below the last entry' was not refused")
    if tree_problems(base, {"raw_mint_files": 15, "per_cpu_stores": 3}):
        sys.exit("ERROR trust-ledger: control: a fall in the tree was refused")
    historical = entry({"unprotected_globals": 96, "static_assert_premises": 22,
                        "raw_sites_qemu": 88}, {})
    measured = {"unprotected_globals": 90, "static_assert_premises": 19}
    falls = tree_problems(historical, measured, require_attributed_falls=True)
    if (len(falls) != 2 or not all(
            any(f"--reason {name}='RULE: ...'" in problem for problem in falls)
            for name in measured)):
        sys.exit("ERROR trust-ledger: control: historical tree falls were not refused at land")
    attributed = entry(measured, {"unprotected_globals": "SetOnce: xHCI and virtio-blk",
                                 "static_assert_premises": "preempt_off: IRQ masks"})
    if (series_problems([historical, attributed])
            or tree_problems(attributed, measured, require_attributed_falls=True)):
        sys.exit("ERROR trust-ledger: control: attributed falls were refused at land")
    if handwritten_assembly_lines({"a/x.S": "mov x0, x1\n",
                                   "a/y.inc": "/* GENERATED by takibi */\n.set A, 8\n",
                                   "build/z.S": "nop\n"}) != 1:
        sys.exit("ERROR trust-ledger: control: generated or build assembly was counted")
    sites = raw_site_counts("qemu", "3\t/w/kernel/arch/kernel/a.tkb\n2\tkernel/kernel/b_evidence.tkb\n",
                            {"kernel/arch/kernel/a.tkb"})
    if sites != {"raw_sites_qemu": 5, "raw_sites_production_qemu": 3,
                 f"{PER_FILE}qemu:kernel/arch/kernel/a.tkb": 3}:
        sys.exit(f"ERROR trust-ledger: control: rawsites misread: {sites}")
    judged = judge_obligation_counts(["; takibi-init-obligation v1\n; rule: init\n",
                                      "; takibi-range-obligation v2\n; rule: add\n",
                                      "; takibi-init-obligation v1\n; rule: size-value\n",
                                      "; takibi-init-obligation v1\n; rule: offset-value\n"])
    if list(judged.values()) != [1, 1, 2]:
        sys.exit(f"ERROR trust-ledger: control: obligations misjudged: {judged}")
    rows = [["check_x.py", "t", "#1"]]
    document = "`scripts/check_x.py` and `scripts/check_trust_ledger.py`"
    missing = named_check_problems(document, rows)
    if not any("check_trust_ledger.py with no row" in p for p in missing):
        sys.exit("ERROR trust-ledger: control: a named check with no row was accepted")
    if not named_check_problems("no script here", [["check_trust_ledger.py", "t", "p"]]):
        sys.exit("ERROR trust-ledger: control: a stale check row was accepted")
    if not named_check_problems("scripts/check_trust_ledger.py", [["check_trust_ledger.py", "t", ""]]):
        sys.exit("ERROR trust-ledger: control: a row with no successor was accepted")
    build = dict(base["counts"], raw_sites_qemu=9)
    gap = [dict(base, counts=build)] + [entry(dict(base["counts"]), {})] * BUILD_ROWS_COMPARED_FROM
    gap.append(entry(dict(build, raw_sites_qemu=8), {}, date="2026-10-27"))
    if not series_problems(gap):
        sys.exit("ERROR trust-ledger: control: a build row's fall across an "
                 "entry without a build went unattributed")
    raw_file = f"{PER_FILE}rpi5:kernel/arch/kernel/a.tkb"
    known = {"raw_sites_qemu": 9, "raw_sites_rpi5": 10, raw_file: 3}
    histories = [entry(known, {}), entry({"raw_sites_rpi5": 11}, {}),
                 entry({"per_cpu_stores": 3}, {})]
    supported = dict(known, raw_sites_rpi5=11)
    if raw_site_growth_problems(histories, supported):
        sys.exit("ERROR trust-ledger: control: independently recorded raw counts refused")
    grown = dict(supported, raw_sites_qemu=10)
    grown[raw_file] = 4
    if raw_site_growth_problems(histories, grown) != [
            "raw_sites_file:rpi5:kernel/arch/kernel/a.tkb grew from 3 to 4; "
            "append the built measurement and its reason",
            "raw_sites_qemu grew from 9 to 10; append the built measurement and its reason"]:
        sys.exit("ERROR trust-ledger: control: raw growth missed across a source-only row")
    # #2409: a changed mint file, with and without a build.
    mint = "kernel/mm/memory_map.tkb"
    built = {"raw_sites_qemu": 9, "raw_sites_rpi5": 10, "raw_sites_amd64": 4}
    old = [entry(built, {}), entry({"per_cpu_stores": 3}, {})]
    new = [dict(old[0], mint_files={mint: "1"}), old[1]]
    for label, series, counts, digest, names, refused in (
            ("changed, no build", new, {}, "2", None, True),
            ("changed, one kernel built", new, {"raw_sites_qemu": 9}, "2", None, True),
            ("changed, AMD64 not built", new,
             {"raw_sites_qemu": 9, "raw_sites_rpi5": 10}, "2", None, True),
            ("changed, built", new, built, "2", None, False),
            ("unchanged, no build", new, {}, "1", None, False),
            ("changed since the commit, no build", old, {}, "2", {mint}, True),
            ("another file changed, no build", old, {}, "2", {"Makefile"}, False),
            ("commit gone, no build", old, {}, "2", None, True)):
        problems = unbuilt_mint_problems(series, counts, {mint: digest}, lambda head: names)
        text = "\n".join(problems)
        if bool(problems) != refused or refused and not (
                mint in text and "--build-dir kernel/build" in text):
            sys.exit(f"ERROR trust-ledger: control: mint file {label}: {problems}")
    planted = dict(base["counts"], raw_mint_files=15)
    receipt = "python3 scripts/check_trust_ledger.py --require-attributed-falls\n"
    if not tree_problems(base, planted, require_attributed_falls=strict_flag(
            RECEIPT_COMMAND.search(receipt).group(1).split())):
        sys.exit("ERROR trust-ledger: control: the receipt passed a planted fall")
    # #1702: langcheck runs the check bare; a fall must fail there too.
    if not tree_problems(base, planted, require_attributed_falls=falls_required([])):
        sys.exit("ERROR trust-ledger: control: the bare run passed a planted fall")
    if receipt_problems({"land.sh": receipt}):
        sys.exit("ERROR trust-ledger: control: the strict receipt was refused")
    if not receipt_problems({"worker.md": "python3 scripts/check_trust_ledger.py\n"}):
        sys.exit("ERROR trust-ledger: control: a permissive receipt was accepted")
    return len(cases) + 25


def append(args):
    reasons, build_dir, date = {}, None, datetime.date.today().isoformat()
    it = iter(args)
    for arg in it:
        if arg == "--reason":
            category, _, text = next(it).partition("=")
            reasons[category] = text
        elif arg == "--build-dir":
            build_dir = Path(next(it))
        elif arg == "--date":
            date = next(it)
        else:
            sys.exit(f"usage: unknown argument {arg}")
    data = json.loads(LEDGER.read_text()) if LEDGER.exists() else {"series": []}
    counts = measure_tree()
    digests = mint_digests()
    refused = []
    if build_dir is not None:
        counts.update(measure_build(build_dir))
        refused = stale_raw_site_problems(build_dir, digests)
    refused = refused or unbuilt_mint_problems(data["series"], counts, digests)
    if refused:
        for problem in refused:
            print(f"ERROR trust-ledger: {problem}")
        sys.exit("ERROR trust-ledger: nothing appended")
    head = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT,
                          capture_output=True, text=True, check=True).stdout.strip()
    changes = reasons if data["series"] else {"*": reasons.get("*", "first entry")}
    data["series"].append({"date": date, "head": head, "counts": counts,
                           "changes": changes})
    if has_raw_sites(counts):
        data["series"][-1]["mint_files"] = digests
    problems = series_problems(data["series"])
    if problems:
        for problem in problems:
            print(f"ERROR trust-ledger: {problem}")
        sys.exit("ERROR trust-ledger: nothing appended; give --reason for each")
    LEDGER.write_text(json.dumps(data, indent=2, sort_keys=False) + "\n")
    print(f"trust-ledger: appended {date} at {head} ({len(counts)} categories)")


def main(argv):
    count = controls()
    if argv[:1] == ["--append"]:
        append(argv[1:])
        return
    if argv[:1] == ["--report"]:
        report(argv[1:])
        return
    if len(argv) == 2 and argv[0] == "--check-raw-sites":
        series = json.loads(LEDGER.read_text())["series"]
        try:
            counts = measure_raw_sites(Path(argv[1]), required=True)
        except OSError as error:
            sys.exit(f"ERROR trust-ledger raw sites: {error}")
        problems = raw_site_growth_problems(series, counts)
        if problems:
            for problem in problems:
                print(f"ERROR trust-ledger raw sites: {problem}", file=sys.stderr)
            sys.exit(1)
        report_pass("trust-ledger-raw-sites",
                    "both normal kernels and the AMD64 boot image fit the recorded "
                    "raw-site budgets",
                    categories=len(counts))
        return
    # GitHub issue #1702: the bare run is langcheck's, and is as strict as
    # land.sh's, so a worker's own gate sees an unattributed fall.
    require_attributed_falls = falls_required(argv)
    if argv and not strict_flag(argv):
        sys.exit(f"usage: {sys.argv[0]} [--require-attributed-falls] "
                 "[--check-raw-sites DIR] [--report [--build-dir DIR]] "
                 "[--append [--reason CAT=TEXT] "
                 "[--build-dir DIR] [--date YYYY-MM-DD]]")
    series = json.loads(LEDGER.read_text())["series"]
    problems = series_problems(series)
    tree = measure_tree()
    if not problems:
        problems = tree_problems(series[-1], tree,
                                 require_attributed_falls=require_attributed_falls)
    problems += receipt_problems({name: (ROOT / name).read_text()
                                  for name in RECEIPT_SOURCES})
    problems += named_check_problems(
        (ROOT / "TRUSTED_BASE.md").read_text(), tsv_rows(TRUST_CHECKS))
    if problems:
        for problem in problems:
            print(f"ERROR trust-ledger: {problem}")
        sys.exit(1)
    report_pass("trust-ledger",
                f"{len(series)} dated entries, every change attributed; the "
                f"tree's {len(tree)} categories within the last entry; "
                f"{count} controls",
                entries=len(series), categories=len(tree), controls=count)


if __name__ == "__main__":
    main(sys.argv[1:])
