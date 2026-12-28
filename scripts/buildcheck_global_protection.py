#!/usr/bin/env python3
"""What the compiler does not judge about the kernel's globals (GitHub issues
#1012 and #2138).

The compiler itself refuses a `let mut` global whose type shows no protection,
and a `scratch` one without `owned_by` (docs/GLOBAL_PROTECTION.md). This check reads
the `--facts globals.tsv` tables of both arm64 kernels, every riscv32 root
(#2418) and the AMD64 boot image (#2785) and refuses what is left:

- a production global that the compiler accepted only because every use of it
  is inside `unsafe`, and that is not in UNSAFE_FORM below. The compiler takes
  that form in every file that may hold `unsafe`; that a global needs it is a
  reviewed decision. A row that names no such global is refused too;
- a changed boundary of root 0's record, one of the two rows: its readers and
  writers, callers, layout and entry assembly are fixed. The other row, the
  AMD64 image's firmware buffer, has no such check;
- a use of the process run lock outside its two raw wrappers.

A kernel from a compiler that lost the rule fails here as well: an unprotected
global has the class `none` in the table.

Production means compiled into a kernel image under kernel/ and outside
kernel/tests and kernel/models. The number of UNSAFE_FORM rows is the
trust-ledger category `unprotected_globals` (scripts/check_trust_ledger.py).

  buildcheck_global_protection.py TABLE...   (GLOBAL_PROTECTION_TABLES, Makefile)
  buildcheck_global_protection.py --summary TABLE...   counts per class
  buildcheck_global_protection.py --control-amd64 TABLE...
      a boot global of the AMD64 image with its class taken away is refused
"""

import collections
import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import kernel_tree

ROOT = pathlib.Path(__file__).resolve().parent.parent
# (file, global) reached only inside `unsafe`: the ledger counts these rows.
UNSAFE_FORM = {
    # Root 0's record: assembly takes the address of its first part, and it is
    # written on both sides of the step that turns the MMU on (maintainer
    # decision, 2026-12-24). boot_root_problems holds its boundary.
    ("kernel/mm/boot_root_storage.tkb", "address_space_backing_root0"),
    # The AMD64 buffer that UEFI and the thunks of efi_entry.S write by its
    # address: the boot CPU alone, before any task, reads it (maintainer
    # decision, 2026-12-28). Nothing holds its boundary but its `private`.
    ("kernel/arch/amd64/boot/firmware.tkb", "amd64_efi"),
}
# The row whose boundary boot_root_problems holds.
BOOT_ROOT = ("kernel/mm/boot_root_storage.tkb", "address_space_backing_root0")
AMD64_BOOT = "kernel/arch/amd64/boot/"
FORMAT = 4
USES_MARK = "# uses"
USE_COLUMNS = ("file", "line", "name", "kind", "function")
HEADER = "# takibi globals, format "
COLUMNS = ("file", "line", "name", "visibility", "qualifier", "type", "protection")
PROTECTED = {"atomic", "lock", "per_cpu", "region", "place", "dma_fixed",
             "protocol", "boot_once", "set_once", "stop", "composite", "slot_owned",
             "handle", "publish", "boot_default"}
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


def process_run_lock_errors(globals_rows, use_rows, origin):
    name = "scheduled_process_run_lock"
    # #1841 slice 11: the lock lives in process_run_guard.tkb so that
    # terminal_state.tkb names the guard without using process.tkb; its
    # address is taken only by the raw mint and release, whose callers
    # scripts/allowed_callers.tsv confines to process.tkb's observing
    # process_run_lock/process_run_unlock(_observed).
    path = "kernel/kernel/process_run_guard.tkb"
    declarations = [row for row in globals_rows if row["name"] == name]
    # GitHub issue #2418: a riscv32 harness kernel or bare program without a
    # scheduler has no such lock. Where it is declared or used, its uses are
    # checked.
    if (not declarations and not any(use[2] == name for use in use_rows)
            and not any(row["file"].startswith("kernel/arch/arm64/")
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


def boot_root_problems(row, origin, text):
    """The boundary of root 0's record that no type states.

    The exact text of its file, the order of the writes included, is
    check_asid_boot_config.py's; the callers of the writer, of the publication
    and of kernel_mmu_activate are the compiler's
    (scripts/allowed_callers.tsv). Here: the uses, the layout that the
    secondary and the assembly rely on, who calls the constructor and the two
    entries, and the publication's assembly.

    On riscv32 (#2418) one hart runs: compiled code, not assembly, enters the
    primary constructor, nothing enters the secondary, and publishing the
    handoff does nothing.
    """
    import call_graph_table
    import check_asid_boot_config
    from struct_layout_gdb import read_structs

    path = "kernel/mm/boot_root_storage.tkb"
    name = "address_space_backing_root0"
    writer = "address_space_initialize_boot_root"
    primary = "kernel_mmu_init"
    secondary = "kernel_mmu_init_secondary"
    publish = "kernel_boot_publish_secondary_root"
    problems = []

    def expect(what, ok):
        if not ok:
            problems.append(f"{origin}: {name}: {what}")

    try:
        expect("must stay one private BootRootStorage in its file",
               (row["file"], row["name"], row["visibility"], row["qualifier"],
                row["type"]) == (path, name, "private", "-", "BootRootStorage"))
        problems += [f"{name}: {message}" for message in
                     check_asid_boot_config.source_problems(
                         check_asid_boot_config.read_sources(ROOT))]
        uses = collections.Counter(
            (file, kind, function) for file, _, used, kind, function
            in parse_use_rows(text, origin) if used == name)
        expect("a use outside its three accessors, or one missing", uses == {
            (path, "write", "boot_root_activate"): 7,
            (path, "address", "boot_root_activate"): 1,
            (path, "read", "boot_root_backing"): 1,
            # The ASID, and the PhysAddr of the L1: the facts call a read of
            # an enum value "read", not "load" (GitHub issue #2803).
            (path, "load", secondary): 1,
            (path, "read", secondary): 1,
        })
        facts = pathlib.Path(origin)
        table = call_graph_table.read(facts.with_name("callgraph.tsv"))
        riscv = any(entry["file"].startswith("kernel/arch/riscv/") for entry in table)
        word = 4 if riscv else 8
        layouts = read_structs(facts.with_name("structs.tsv"))
        expect("the handoff must be two consecutive words",
               layouts.get("SecondaryBootstrapHandoff") == [
                   ("l1_physical", "0"), ("asid", str(word)), (".size", str(2 * word)),
                   (".members", "2")])
        expect("the handoff must start the record, before the backing",
               layouts.get("BootRootStorage", [])[:2] == [
                   ("secondary", "0"), ("backing", str(2 * word))])
        boundary = {writer: {primary}, primary: {"kernel_platform_boot_start"} if riscv else set(),
                    secondary: set()}
        for callee, allowed in boundary.items():
            callers = {entry["name"] for entry in table
                       if any(call_graph_table.callee_name(value) == callee
                              for value in entry["callees"])}
            expect(f"{callee} must have the callers {sorted(allowed)}, not {sorted(callers)}",
                   callers == allowed)
        expect("a boot function is used as a value", not any(
            call_graph_table.callee_name(value) in boundary
            for entry in table for value in entry["values"]))
        for function in boundary:
            definitions = [entry for entry in table if entry["name"] == function]
            expect(f"{function} must be one mmu_off function",
                   len(definitions) == 1
                   and "mmu_off" in definitions[0]["declared"].split(","))

        if riscv:
            sources = [path for path in kernel_tree(ROOT, "*.S")
                       if path.relative_to(ROOT).as_posix().startswith(
                           ("kernel/arch/riscv/", "kernel/tests/riscv32_core/"))]
            texts = {path.name: path.read_text(encoding="ascii") for path in sources}
            for function in (primary, secondary):
                expect(f"riscv assembly must not name {function}",
                       not any(re.search(rf"\b{function}\b", asm) for asm in texts.values()))
            leaf = texts["core_probe.S"].split(publish + ":\n", 1)[1].split(".size", 1)[0]
            expect("core_probe.S: the publication must be a bare return",
                   leaf.split() == ["ret"])
            return problems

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
            expect(f"{filename}: the publication's assembly changed",
                   [" ".join(line.split()) for line in body.splitlines()
                    if line.strip()] == instructions)
            for function in (primary, secondary):
                expect(f"{filename}: must call {function} once",
                       len(re.findall(rf"(?m)^\s*bl[ \t]+{function}[ \t]*$", asm)) == 1)
    except (OSError, ValueError, IndexError, KeyError, SystemExit,
            call_graph_table.TableError) as error:
        problems.append(f"{origin}: {name}: its boundary cannot be read: {error}")
    return problems


def globals_of(tables):
    """(file, name) -> row, the union over the kernels."""
    found = {}
    for origin, text in tables:
        for row in parse_table(text, origin):
            if production(row["file"]):
                key = (row["file"], row["name"])
                # A class can rest on one program's uses (`publish`), so one
                # kernel may lack it: the union keeps the unprotected row,
                # whatever the order of the tables.
                if key not in found or (unprotected(row) and not unprotected(found[key])):
                    found[key] = row
    if not found:
        raise TableError("no production globals in the tables")
    return found


def check(found, unsafe_form=frozenset(UNSAFE_FORM)):
    errors = []
    open_rows = {k for k, r in found.items() if unprotected(r)}
    for key in sorted(open_rows - unsafe_form):
        row = found[key]
        errors.append(
            f"{row['file']}:{row['line']}: global '{row['name']}: {row['type']}' states no "
            "protection, and the compiler takes it only because every use is inside "
            "`unsafe`; give it a class (docs/GLOBAL_PROTECTION.md), or, after a "
            "maintainer decision, a row in UNSAFE_FORM (#2138)")
    for file, name in sorted(unsafe_form - open_rows):
        why = "states its protection now" if (file, name) in found else "is no production global"
        errors.append(f"UNSAFE_FORM: stale row {file} {name}: it {why}; delete the row")
    return errors


def summary(found):
    counts = collections.Counter(
        "scratch" if r["qualifier"] == "scratch" and unprotected(r)
        else r["protection"] for r in found.values())
    return ", ".join(f"{k} {v}" for k, v in sorted(counts.items()))


def amd64_control(tables):
    """(refusals seen, why a boot global of the AMD64 image without a class passes)

    TABLES are the check's own inputs, as (origin, text): a build that no
    longer hands it the boot image's table fails here (GitHub issue #2785).
    The plant takes the class from one of that image's boot globals.
    """
    boot = [(index, row) for index, (origin, text) in enumerate(tables)
            for row in parse_table(text, origin)
            if row["file"].startswith(AMD64_BOOT) and not unprotected(row)]
    if not boot:
        return 0, ["no protected global of the AMD64 boot image among the inputs"]
    index, row = boot[0]
    origin, text = tables[index]
    cells = [row[column] for column in COLUMNS]
    old = "\t".join(cells) + "\n"
    new = "\t".join(cells[:-1] + ["none"]) + "\n"
    planted = list(tables)
    planted[index] = (origin, text.replace(old, new, 1))
    added = set(check(globals_of(planted))) - set(check(globals_of(tables)))
    seen = [error for error in added if f"global '{row['name']}: " in error
            and "states no protection" in error]
    if len(added) == 1 and len(seen) == 1:
        return len(seen), []
    return 0, [f"{row['name']} without its class gave {sorted(added)}"]


def main(argv):
    show = "--summary" in argv
    plant = argv[:1] == ["--control-amd64"]
    if plant:
        argv = argv[1:]
    paths = [arg for arg in argv if arg != "--summary"]
    if not paths or any(path.startswith("--") for path in paths):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        tables = [(p, pathlib.Path(p).read_text(encoding="utf-8")) for p in paths]
        if plant:
            refusals, problems = amd64_control(tables)
            for problem in problems:
                print(f"FAIL global-protection-control-amd64: {problem}", file=sys.stderr)
            if not problems:
                report_pass("global-protection-control-amd64",
                            "an AMD64 boot global without its class is refused",
                            refused=refusals)
            return 1 if problems else 0
        found = globals_of(tables)
        if show:
            print(summary(found))
            return 0
        errors = check(found)
        for origin, text in tables:
            rows = parse_table(text, origin)
            errors += process_run_lock_errors(rows, parse_use_rows(text, origin), origin)
            for row in rows:
                if (row["file"], row["name"]) == BOOT_ROOT:
                    errors += boot_root_problems(row, origin, text)
    except (TableError, OSError) as error:
        print(f"global-protection: {error}", file=sys.stderr)
        return 1
    if errors:
        for error in errors:
            print(f"global-protection: {error}", file=sys.stderr)
        return 1
    report_pass("global-protection",
                f"{len(found)} production globals; {len(UNSAFE_FORM)} reached only inside "
                f"unsafe, root 0's boundary unchanged ({summary(found)})",
                globals=len(found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
