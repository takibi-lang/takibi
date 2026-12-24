#!/usr/bin/env python3
"""The global protection ratchet (GitHub issue #1012 slice 1).

Reads the compiler's `--facts globals.tsv` tables of both arm64 kernels and
the riscv32 harness kernels (#2418)
(docs/GLOBAL_PROTECTION.md) and refuses:

- a production `let mut` global whose type shows no protection (protection
  `none`, or a `scratch` global without `slot_owned` protection) and that is not listed in
  scripts/global_protection_allowlist.tsv;
- a listed row that no longer names such a global (it was migrated,
  renamed or deleted): the list only shrinks, and a stale row would let
  the next unprotected global of that name in for free;
- a duplicate row, a row without a reader cell, an empty table;
- a reader cell that is neither `unreviewed...` nor `read-by NAME[,NAME...]: why`,
  or a NAME that is not a reader of that global: a function must have a use of
  the global other than a write in the uses table, and a path with a slash must
  be a file naming the global. This shows the reader exists, nothing about
  whether it is correct (docs/GLOBAL_PROTECTION.md).

Production means compiled into a kernel image under kernel/ and outside
kernel/tests and kernel/models. The row count of the allow-list is the
ledger category `unprotected_globals` (scripts/check_trust_ledger.py), so a
rise needs an issue there and a fall names its rule.

  buildcheck_global_protection.py TABLE...   (GLOBAL_PROTECTION_TABLES, Makefile)
  buildcheck_global_protection.py --summary TABLE...   counts per class

GitHub issue #1201: a migration deletes its rows with the script rather than
with a hand filter (one emptied the whole list during #1012 slice 3):

  buildcheck_global_protection.py --drop NAME [--drop NAME...] TABLE...
  buildcheck_global_protection.py --prune TABLE...

NAME is a global's name, or FILE:NAME when two files share it. --drop
removes the rows it names, and refuses a name that matches no row or that
still names an unprotected global. --prune removes every stale row. Either
writes the list only if every still-unprotected global keeps its row and
nothing but the removed rows changed; comments and order are kept. The
tables are the kernelbuild's, GLOBAL_PROTECTION_TABLES in the Makefile:
kernel/build/{qemu,rpi5}/main.o.facts/globals.tsv.
"""

import collections
import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
ALLOWLIST = ROOT / "scripts" / "global_protection_allowlist.tsv"
# 2026-11-08 #1159 (3A): a scalar global that only a debugger writes is
# protected by having no program writer, which buildcheck_unread_globals.py
# refuses for every row of this table. Listing it is what grants the class.
# 2026-12-24 #2138: only for a plain `usize`. A word that starts at zero is an
# AtomicWord; test_reverted_control starts at another value, to be file-backed
# for the image patch, and no other file can give an AtomicWord one.
DEBUGGER_SET = ROOT / "scripts" / "debugger_set_globals.tsv"
DEBUGGER_SET_TYPES = {"usize"}
FORMAT = 3
USES_MARK = "# uses"
USE_COLUMNS = ("file", "line", "name", "kind", "function")
WRITE_KINDS = {"write", "atomic_store"}
READ_BY = re.compile(r"read-by ([^\s:,]+(?:,[^\s:,]+)*): \S")
HEADER = "# takibi globals, format "
COLUMNS = ("file", "line", "name", "visibility", "qualifier", "type", "protection")
PROTECTED = {"atomic", "lock", "per_cpu", "region", "place", "dma_fixed",
             "protocol", "boot_once", "set_once", "stop", "composite", "slot_owned",
             "debugger_set", "handle", "exception_publication", "asid_initializer", "boot_root_initializer"}
SCOPED = {"exception_publication", "asid_initializer", "boot_root_initializer"}
UNPROTECTED = {"none"}


class TableError(Exception):
    pass


def parse_table(text, origin):
    lines = text.splitlines()
    if not lines or not lines[0].startswith(HEADER):
        raise TableError(f"{origin}: not a takibi globals table")
    version = lines[0][len(HEADER):].split(";", 1)[0]
    if version != str(FORMAT):
        raise TableError(f"{origin}: format {version}, this reader knows {FORMAT}")
    if len(lines) < 2 or tuple(lines[1].split("\t")) != COLUMNS:
        raise TableError(f"{origin}: column header is not {COLUMNS}")
    rows = []
    for number, line in enumerate(lines[2:], start=3):
        # Format 2 (GitHub issue #769): the uses table follows; this reader
        # needs only the globals.
        if line == USES_MARK:
            break
        cells = line.split("\t")
        if len(cells) != len(COLUMNS):
            raise TableError(f"{origin}:{number}: {len(cells)} cells, not {len(COLUMNS)}")
        row = dict(zip(COLUMNS, cells))
        if row["protection"] in SCOPED:
            raise TableError(f"{origin}:{number}: {row['protection']} is derived only by the scoped build admission, never accepted from a raw table")
        if row["protection"] not in PROTECTED | UNPROTECTED:
            raise TableError(f"{origin}:{number}: unknown protection {row['protection']!r}")
        rows.append(row)
    if not rows:
        raise TableError(f"{origin}: no rows")
    return rows


def parse_use_rows(text, origin):
    lines = text.splitlines()
    if USES_MARK not in lines:
        return []
    start = lines.index(USES_MARK) + 1
    if start == len(lines) or tuple(lines[start].split("\t")) != USE_COLUMNS:
        raise TableError(f"{origin}: use columns are not {USE_COLUMNS}")
    rows = []
    for number, line in enumerate(lines[start + 1:], start + 2):
        cells = tuple(line.split("\t"))
        if len(cells) != len(USE_COLUMNS):
            raise TableError(f"{origin}:{number}: malformed global use row")
        rows.append(cells)
    return rows


def use_readers(rows):
    """Global name to functions with a use of it that is not a write."""
    readers = collections.defaultdict(set)
    for _, _, name, kind, function in rows:
        if kind not in WRITE_KINDS:
            readers[name].add(function)
    return readers


def process_run_lock_errors(globals_rows, use_rows, origin):
    name = "scheduled_process_run_lock"
    # #1841 slice 11: the lock lives in process_run_guard.tkb so that
    # terminal_state.tkb names the guard without using process.tkb; its
    # address is taken only by the raw mint and release, whose callers
    # scripts/allowed_callers.tsv confines to process.tkb's observing
    # process_run_lock/process_run_unlock(_observed).
    path = "kernel/kernel/process_run_guard.tkb"
    declarations = [row for row in globals_rows if row["name"] == name]
    # GitHub issue #2418: a riscv32 harness kernel without a scheduler has no
    # such lock. Where it is declared or used, its uses are checked.
    if (not declarations and not any(use[2] == name for use in use_rows)
            and any(row["file"].startswith("kernel/arch/riscv/")
                    for row in globals_rows)):
        return []
    if len(declarations) != 1 or declarations[0]["file"] != path:
        return [f"{origin}: {name} must have one declaration in {path}"]
    expected = collections.Counter(
        (path, "address", function) for function in
        ("process_run_guard_mint_raw", "process_run_guard_release_raw"))
    observed = collections.Counter(
        (file, kind, function) for file, _, global_name, kind, function in use_rows
        if global_name == name)
    return [
        f"{origin}: {name}: {verdict} {kind} use at {file}:{function} ({count})"
        for verdict, uses in (("unexpected", observed - expected),
                              ("missing", expected - observed))
        for (file, kind, function), count in sorted(uses.items())
    ]


def production(file):
    parts = pathlib.PurePosixPath(file).parts
    return len(parts) > 1 and parts[0] == "kernel" and parts[1] not in ("tests", "models")


def unprotected(row):
    return row["protection"] in UNPROTECTED or (
        row["qualifier"] == "scratch" and row["protection"] != "slot_owned")


def debugger_set_names(path=DEBUGGER_SET):
    lines = path.read_text(encoding="utf-8").splitlines()[1:]
    return {line.split("\t")[0] for line in lines if line.strip()}


def exception_publication_admitted(row, origin, source=None, table=None, rules=None):
    """One approved admission, not a generic published-record class.

    The compiler enforces builtin publication and per_cpu access. Exact source
    adapters close association and success-before-read; the compiled call graph
    closes foreign and pointer callers. Missing evidence never grants admission.
    """
    from check_exception_cpu_snapshots import PATH, MIRROR, CALLERS, problems
    if (row['file'], row['name'], row['visibility'], row['qualifier'],
            row['type'], row['protection']) != (PATH, MIRROR, 'private', '-',
                                                '[CrashSnapshot;4]', 'none'):
        return False
    import call_graph_table
    from kernel_caller_facts import read_list, problems_in, controls_fail
    try:
        if source is None:
            source = (ROOT / PATH).read_text(encoding='ascii')
        if problems(source):
            return False
        if table is None:
            table = call_graph_table.read(pathlib.Path(origin).with_name('callgraph.tsv'))
        if not table or not any(r['file'] == PATH for r in table):
            return False
        # Even an otherwise allowed adapter may not export a protocol helper
        # as a function value and evade its direct caller boundary.
        if any(call_graph_table.callee_name(value) in CALLERS
               for row in table for value in row['values']):
            return False
        if rules is None:
            rules = read_list()
        for helper, names in CALLERS.items():
            matches = [r for r in rules if r['helper'] == helper]
            if len(matches) != 1 or matches[0]['allowed'] != {(PATH, n) for n in names}:
                return False
            if problems_in(matches[0], table) or controls_fail(matches[0], table):
                return False
        return True
    except (OSError, ValueError, StopIteration, call_graph_table.TableError):
        return False


def asid_initializer_admitted(row, origin, sources=None, table=None, rules=None, structs=None):
    """Only the two actual ASID words, after source/type/layout/caller evidence.

    Privacy/no_copy and linear flow are compiler guarantees. This admission
    retains a closed bootstrap mint/caller boundary, not a generic boot-cell
    class or a proof of temporal uniqueness across assembly.
    """
    from check_asid_boot_config import PATH, ASID, WORDS, CALLERS, read_sources, source_problems, layout_problems
    if (row['file'] != PATH or row['name'] not in WORDS or
            (row['visibility'], row['qualifier'], row['type'], row['protection']) !=
            ('private', '-', 'AsidBootWord', 'none')):
        return False
    import call_graph_table
    from kernel_caller_facts import read_list, problems_in, controls_fail, ListError
    from struct_layout_gdb import read_structs
    try:
        if sources is None:
            sources = read_sources(ROOT)
        if source_problems(sources):
            return False
        if structs is None:
            structs = read_structs(pathlib.Path(origin).with_name('structs.tsv'))
        if layout_problems(structs):
            return False
        if table is None:
            table = call_graph_table.read(pathlib.Path(origin).with_name('callgraph.tsv'))
        if not table:
            return False
        signatures = {
            'asid_boot_writer_mint': (PATH, [], 'AsidInitWriter', {'mmu_off', 'unsafe'}),
            'asid_boot_config_initialize': (PATH, ['writer: sink AsidInitWriter', 'bits: usize'], '-', {'mmu_off'}),
            'asid_init': (ASID, [], '-', {'mmu_off', 'unsafe'}),
            'asid_width_bits': (PATH, [], 'usize', set()),
            'asid_highest_value': (PATH, [], 'usize', set()),
        }
        for name, (file, params, returns, declared) in signatures.items():
            definitions = [r for r in table if r['name'] == name]
            if len(definitions) != 1:
                return False
            actual = definitions[0]
            if ((actual['file'], actual['params'], actual['returns']) != (file, params, returns)
                    or set(actual['declared'].split(',')) - {'-'} != declared):
                return False
            if not declared and (actual['effects'] or actual['callees']):
                return False
        if any(call_graph_table.callee_name(value) in CALLERS
               for entry in table for value in entry['values']):
            return False
        if rules is None:
            rules = read_list()
        for helper, allowed in CALLERS.items():
            matches = [r for r in rules if r['helper'] == helper]
            if len(matches) != 1 or matches[0]['allowed'] != allowed:
                return False
            if problems_in(matches[0], table) or controls_fail(matches[0], table):
                return False
        return True
    except (OSError, ValueError, SystemExit, KeyError, StopIteration, ListError, call_graph_table.TableError):
        return False


def boot_root_initializer_admitted(row, origin, text):
    """Check the closed root-0 writer and the two-word secondary handoff."""
    import call_graph_table
    from struct_layout_gdb import read_structs

    path = "kernel/mm/address_space.tkb"
    name = "address_space_backing_root0"
    writer = "address_space_initialize_boot_root"
    primary = "kernel_mmu_init"
    secondary = "kernel_mmu_init_secondary"
    publish = "kernel_boot_publish_secondary_root"
    if (row["file"], row["name"], row["visibility"], row["qualifier"],
            row["type"], row["protection"]) != (
            path, name, "private", "-", "BootRootStorage", "none"):
        return False

    try:
        root_uses = [use for use in parse_use_rows(text, origin) if use[2] == name]
        if any(file != path or kind not in {"load", "write", "address"}
               for file, _, _, kind, _ in root_uses):
            return False
        source = (ROOT / path).read_text(encoding="ascii").splitlines()

        def use_lines(kind, function=None):
            return [int(line) - 1 for _, line, _, k, fn in root_uses
                    if k == kind and (function is None or fn == function)]

        writes = use_lines("write")
        addresses = use_lines("address")
        reads = use_lines("load", secondary)
        if (len(writes) != 7 or writes != use_lines("write", writer)
                or len(addresses) != 1 or addresses != use_lines("address", writer)
                or len(reads) != 2 or reads[1] != reads[0] + 1):
            return False
        publication = addresses[0]
        if writes != list(range(publication - 2, publication)) + list(range(publication + 2, publication + 7)):
            return False
        handoff = f"{name}.secondary"
        backing = f"{name}.backing"
        expected = [
            f"{handoff}.l1_physical = l1_physical;",
            f"{handoff}.asid = numeric_asid;",
            f"{publish}(&{handoff});",
            "kernel_mmu_activate(l1_physical, numeric_asid);",
            f"{backing}.l1_physical = l1_physical;",
            f"{backing}.branch_table_physical = branch_table_physical;",
            f"{backing}.asid = numeric_asid;",
            f"{backing}.asid_generation = generation;",
            f"{backing}.live = true;",
        ]
        if [line.strip() for line in source[publication - 2:publication + 7]] != expected:
            return False
        if [source[i].strip() for i in reads] != [
                f"kernel_mmu_activate({handoff}.l1_physical,", f"{handoff}.asid);"]:
            return False

        facts = pathlib.Path(origin)
        layouts = read_structs(facts.with_name("structs.tsv"))
        if layouts.get("SecondaryBootstrapHandoff") != [
                ("l1_physical", "0"), ("asid", "8"), (".size", "16"), (".members", "2")]:
            return False
        if layouts.get("BootRootStorage", [])[:2] != [("secondary", "0"), ("backing", "16")]:
            return False
        table = call_graph_table.read(facts.with_name("callgraph.tsv"))
        boundary = {writer: {primary}, primary: set(), secondary: set(), publish: {writer}}
        for callee, allowed in boundary.items():
            callers = {entry["name"] for entry in table
                       if any(call_graph_table.callee_name(value) == callee
                              for value in entry["callees"])}
            if callers != allowed:
                return False
        if any(call_graph_table.callee_name(value) in boundary
               for entry in table for value in entry["values"]):
            return False
        for function in (writer, primary, secondary):
            definitions = [entry for entry in table if entry["name"] == function]
            if (len(definitions) != 1 or definitions[0]["file"] != path
                    or "mmu_off" not in definitions[0]["declared"].split(",")):
                return False

        asm_root = ROOT / "kernel/arch/arm64/boot"
        bodies = {
            "entry.S": ["adrp x1, boot_warm_flag", "add x1, x1, :lo12:boot_warm_flag",
                        "ldr x1, [x1]", "cbz x1, 1f", "dc cvac, x0", "add x0, x0, #8",
                        "dc cvac, x0", "1:", "dsb sy", "ret"],
            "entry_qemu.S": ["dsb sy", "ret"],
        }
        for filename, instructions in bodies.items():
            asm = (asm_root / filename).read_text(encoding="ascii")
            body = asm.split(publish + ":\n", 1)[1].split(".size", 1)[0]
            if [" ".join(line.split()) for line in body.splitlines() if line.strip()] != instructions:
                return False
            for function in (primary, secondary):
                if len(re.findall(rf"(?m)^\s*bl[ \t]+{function}[ \t]*$", asm)) != 1:
                    return False
        return True
    except (OSError, ValueError, IndexError, KeyError, SystemExit, call_graph_table.TableError):
        return False


def globals_of(tables, debugger_set=None):
    """(file, name) -> row, the union over the kernels. A scalar row named
    in scripts/debugger_set_globals.tsv is classified `debugger_set`."""
    if debugger_set is None:
        debugger_set = debugger_set_names()
    found = {}
    for origin, text in tables:
        for row in parse_table(text, origin):
            if production(row["file"]):
                if (row["name"] in debugger_set and row["protection"] in UNPROTECTED
                        and row["type"] in DEBUGGER_SET_TYPES):
                    row = dict(row, protection="debugger_set")
                if exception_publication_admitted(row, origin):
                    row = dict(row, protection="exception_publication")
                if asid_initializer_admitted(row, origin):
                    row = dict(row, protection="asid_initializer")
                if boot_root_initializer_admitted(row, origin, text):
                    row = dict(row, protection="boot_root_initializer")
                key = (row["file"], row["name"])
                previous = found.get(key)
                if previous and previous['protection'] != row['protection'] and (
                        previous['protection'] in SCOPED or row['protection'] in SCOPED):
                    # Every platform must supply all premises; union order may
                    # not hide a platform whose evidence is missing or invalid.
                    found[key] = dict(row, protection='none')
                else:
                    found.setdefault(key, row)
    if not found:
        raise TableError("no production globals in the tables")
    return found


def parse_allowlist(text, origin=str(ALLOWLIST)):
    rows, errors = {}, []
    for number, line in enumerate(text.splitlines(), start=1):
        if not line.strip() or line.startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 3 or not cells[2].strip():
            errors.append(f"{origin}:{number}: want file<TAB>name<TAB>reader")
            continue
        key = (cells[0], cells[1])
        if key in rows:
            errors.append(f"{origin}:{number}: duplicate row {cells[0]} {cells[1]}")
        rows[key] = cells[2]
    return rows, errors


def check(found, allowed):
    errors = []
    open_rows = {k for k, r in found.items() if unprotected(r)}
    for key in sorted(open_rows - set(allowed)):
        row = found[key]
        errors.append(
            f"{row['file']}:{row['line']}: global '{row['name']}: {row['type']}' shows no "
            "protection in its type (AtomicWord, LockedCell, RegionPool, Place, per_cpu, "
            "region, dma_fixed, protocol, BootOnce, or a struct of those); give it one, or "
            "list it in scripts/global_protection_allowlist.tsv with its reader (#1012)")
    for key in sorted(set(allowed) - open_rows):
        why = "is now protected" if key in found else "is no longer a production global"
        errors.append(f"{ALLOWLIST.name}: stale row {key[0]} {key[1]}: {why}; delete the row")
    return errors


def reader_errors(allowed, readers, root=ROOT):
    """A reviewed row's named readers exist; `unreviewed` rows name none."""
    errors = []
    for (file, name), cell in sorted(allowed.items()):
        if cell.startswith("unreviewed"):
            continue
        match = READ_BY.match(cell)
        if not match:
            errors.append(f"{ALLOWLIST.name}: {file} {name}: reader is neither unreviewed "
                          "nor 'read-by NAME[,NAME...]: why'")
            continue
        for reader in match.group(1).split(","):
            if "/" in reader:
                path = root / reader
                if not path.is_file() or not re.search(
                        rf"\b{re.escape(name)}\b", path.read_text(encoding="utf-8")):
                    errors.append(f"{ALLOWLIST.name}: {file} {name}: {reader} does not "
                                  "exist or does not name the global")
            elif reader not in readers.get(name, ()):
                errors.append(f"{ALLOWLIST.name}: {file} {name}: {reader} has no use of "
                              "the global other than a write")
    return errors


def unreviewed_count(allowed):
    return sum(1 for cell in allowed.values() if cell.startswith("unreviewed"))


def stale_keys(found, allowed):
    open_rows = {k for k, r in found.items() if unprotected(r)}
    return set(allowed) - open_rows


def drop_keys(found, allowed, names):
    """The rows NAMES select, or the errors that refuse the drop."""
    keys, errors = set(), []
    stale = stale_keys(found, allowed)
    for name in names:
        if ":" in name:
            file, bare = name.rsplit(":", 1)
            matches = {k for k in allowed if k == (file, bare)}
        else:
            matches = {k for k in allowed if k[1] == name}
        if not matches:
            errors.append(f"--drop {name}: no row of {ALLOWLIST.name} names it")
        for key in sorted(matches - stale):
            errors.append(f"--drop {name}: {key[0]} {key[1]} is still an unprotected "
                          "global; protect it before dropping its row")
        keys |= matches & stale
    return keys, errors


def rewrite_allowlist(text, found, removed):
    """TEXT without the rows REMOVED, or TableError when the result would
    lose a row an unprotected global still needs, or change anything else."""
    kept_lines = []
    for line in text.splitlines(keepends=True):
        cells = line.rstrip("\n").split("\t")
        if (line.strip() and not line.startswith("#") and len(cells) == 3
                and (cells[0], cells[1]) in removed):
            continue
        kept_lines.append(line)
    result = "".join(kept_lines)
    before, before_errors = parse_allowlist(text)
    after, after_errors = parse_allowlist(result)
    if before_errors or after_errors:
        raise TableError("the allow-list is malformed; fix it by hand first: "
                         + "; ".join(before_errors + after_errors))
    lost = {k for k, r in found.items() if unprotected(r)} - set(after)
    if lost:
        raise TableError("refusing to write: rows for still-unprotected globals would "
                         "be lost: " + ", ".join(f"{f} {n}" for f, n in sorted(lost)))
    if set(before) - set(after) != set(removed) or set(after) - set(before):
        raise TableError("refusing to write: the rewrite changed rows other than "
                         "the ones removed")
    if any(after[k] != before[k] for k in after):
        raise TableError("refusing to write: a kept row's reader changed")
    return result


def summary(found):
    counts = collections.Counter(
        "scratch" if r["qualifier"] == "scratch" and unprotected(r)
        else r["protection"] for r in found.values())
    return ", ".join(f"{k} {v}" for k, v in sorted(counts.items()))


def edit(found, drops, prune):
    text = ALLOWLIST.read_text(encoding="utf-8")
    allowed, errors = parse_allowlist(text)
    if errors:
        for error in errors:
            print(f"global-protection: {error}", file=sys.stderr)
        return 1
    removed, errors = drop_keys(found, allowed, drops)
    if prune:
        removed |= stale_keys(found, allowed)
    if errors:
        for error in errors:
            print(f"global-protection: {error}", file=sys.stderr)
        return 1
    try:
        result = rewrite_allowlist(text, found, removed)
    except TableError as error:
        print(f"global-protection: {error}", file=sys.stderr)
        return 1
    ALLOWLIST.write_text(result, encoding="utf-8")
    for file, name in sorted(removed):
        print(f"global-protection: dropped {file} {name}")
    print(f"global-protection: {len(allowed)} -> {len(allowed) - len(removed)} rows")
    return 0


def main(argv):
    show = "--summary" in argv
    prune = "--prune" in argv
    drops, paths, index = [], [], 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--drop":
            if index + 1 >= len(argv):
                print("global-protection: --drop needs a NAME", file=sys.stderr)
                return 2
            drops.append(argv[index + 1])
            index += 2
            continue
        if arg not in ("--summary", "--prune"):
            paths.append(arg)
        index += 1
    if not paths:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        tables = [(p, pathlib.Path(p).read_text(encoding="utf-8")) for p in paths]
        found = globals_of(tables)
    except (TableError, OSError) as error:
        print(f"global-protection: {error}", file=sys.stderr)
        return 1
    if show:
        print(summary(found))
        return 0
    if drops or prune:
        return edit(found, drops, prune)
    allowed, errors = parse_allowlist(ALLOWLIST.read_text(encoding="utf-8"))
    errors += check(found, allowed)
    readers = collections.defaultdict(set)
    try:
        for origin, text in tables:
            uses = parse_use_rows(text, origin)
            errors += process_run_lock_errors(parse_table(text, origin), uses, origin)
            for name, functions in use_readers(uses).items():
                readers[name] |= functions
    except TableError as error:
        print(f"global-protection: {error}", file=sys.stderr)
        return 1
    errors += reader_errors(allowed, readers)
    if errors:
        for error in errors:
            print(f"global-protection: {error}", file=sys.stderr)
        return 1
    open_count = sum(1 for r in found.values() if unprotected(r))
    report_pass("global-protection",
                f"{len(found)} production globals; {open_count} unprotected, all "
                f"allow-listed, {unreviewed_count(allowed)} of those rows unreviewed "
                f"({summary(found)})",
                globals=len(found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
