#!/usr/bin/env python3
"""List every per_cpu field a task could carry across a move (#1331).

The compiler keeps a CpuHere from leaving its preempt_off region, and it makes
each access name this CPU's element. It says nothing about the VALUE: a field
written in one region and read in another is read from whichever CPU the task
stands on by then, and #1012's ratchet counts a per_cpu global as protected.
syscall_ext2_reader had that shape (#1323). Whether it is a defect is a
judgment about what the value means, so this check holds the judgment rather
than making it: every field of every `struct per_cpu` has a row of
scripts/per_cpu_carried_fields.tsv with

    cpu           the value describes this CPU, so a moved task rightly gets
                  the new CPU's answer
    not-migrated  only a context that never moves reads it
    task          the value belongs to one task's operation; the reason says
                  what a move does to it, and why that is tolerated

and the functions that write and read it, plus how many lexical regions touch
it (a function's own body is one region where no block encloses the use). A
new reader, writer or region is refused until the row is reviewed again. A
reader that returns the field (`return store[cpu].field;`) hands it out of the
region, so its callers are a column too. There is no computed "crosses regions" answer: one lexical region runs many times, so
a read below a write can still see an earlier run's value (MoveCostOpen does).

A use that is not `store[authority].field...` (an address, a whole element) is
refused: it would carry the field out of what this list can see. The address of
a `ClaimCell` field is admitted, and counts as a read and a write: the compiler
lends its value only to who claimed it (kernel/lib/claim_cell.tkb). The address
of an `AtomicWord` field is admitted as the operand of a load or a store of the
cell, and counts as that read or write (#2182).
"""

import re
import sys
from bisect import bisect_right
from pathlib import Path

from pass_line import report_pass
from source_scan import FrozenMap, code_only, function_header, kernel_tree, per_file

ROOT = Path(__file__).resolve().parent.parent
TABLE = ROOT / "scripts" / "per_cpu_carried_fields.tsv"
VERDICTS = ("cpu", "not-migrated", "task")
COLUMNS = ("store", "field", "verdict", "regions", "writers", "readers", "callers", "reason")

FUNCTION = function_header()
STRUCT = re.compile(r"\bstruct\s+per_cpu\s+(\w+)\s*\{([^}]*)\}")
CLAIM = re.compile(r"(\w+)\s*:\s*ClaimCell\(")
CELL = re.compile(r"(\w+)\s*:\s*AtomicWord\b")
CELL_USE = re.compile(r"\batomic_word_(load|store)(?:_relaxed)?\s*\(\s*$")
FIELD = re.compile(r"(?:^|[;{\s])(?:private\s+)?(\w+)\s*:", re.M)
GLOBAL = re.compile(r"\blet\s+mut\s+(\w+)\s*:\s*\[\s*(\w+)\s*;\s*KERNEL_MAX_CORES\s*\]")
REGION = re.compile(r"\bpreempt_off\s*\(\s*\w+\s*\)\s*\{")


@per_file
def masked(source):
    return code_only(source)


@per_file
def function_starts(code):
    return tuple((m.start(), m.end(), m.group(1)) for m in FUNCTION.finditer(code))


def frozen_scan(fields, uses, problems):
    return (frozenset(fields),
            FrozenMap({key: tuple(frozenset(items) for items in entry)
                       for key, entry in uses.items()}), tuple(problems))


def blocks_of(code):
    """(start, end) of each preempt_off block, in source order."""
    found = []
    for match in REGION.finditer(code):
        depth = 1
        at = match.end()
        while at < len(code) and depth:
            depth += {"{": 1, "}": -1}.get(code[at], 0)
            at += 1
        found.append((match.start(), at))
    return found


@per_file
def scan_file(code):
    """One file's declared fields, its uses {key: (writers, readers, regions)},
    and its refused shapes."""
    # A file that declares no per_cpu struct has no field and no store.
    if "per_cpu" not in code:
        return frozen_scan((), {}, ())
    fields, claimed, cells = set(), set(), set()
    for name, body in STRUCT.findall(code):
        fields.update((name, field) for field in FIELD.findall(body))
        claimed.update((name, field) for field in CLAIM.findall(body))
        cells.update((name, field) for field in CELL.findall(body))
    types = {name for name, _ in fields}
    stores = {g: t for g, t in GLOBAL.findall(code) if t in types}
    uses = {}
    problems = []
    if not stores:
        return frozen_scan(fields, uses, problems)
    # Same length, so positions and line numbers still hold.
    body = GLOBAL.sub(lambda m: " " * len(m.group(0)), code)
    starts = function_starts(body)
    start_offsets = tuple(start for start, _, _ in starts)
    blocks = blocks_of(body)
    # The compiler requires a bare MachineStopped parameter before the place.
    # Index its destination offsets once. The value operand remains a read.
    stopped_destinations = {
        match.end() for match in re.finditer(r"\bstopped_store\s*\(\s*\w+\s*,\s*", body)
    }
    for store, element in stores.items():
        shape = re.compile(
            # Skip non-candidates before entering the optional address prefix.
            # Comment masking leaves long runs of spaces in large files.
            r"(?=[&" + store[0] + r"])((?<!&)&\s*)?\b" + store + r"\b(?:\s*\[\s*\w+\s*\]\s*\.\s*(\w+)"
            r"((?:\s*\.\s*\w+|\s*\[[^\]]*\])*)(\s*(?:[-+*/%|&^]|<<|>>)?=(?!=))?)?")
        for match in shape.finditer(body):
            field = match.group(2)
            # Locate the containing header once, rather than walking every
            # preceding function for every field use (including controls).
            index = bisect_right(start_offsets, match.start()) - 1
            function = starts[index][2] if index >= 0 else "<top level>"
            lent = bool(match.group(1)) and (element, field) in claimed
            cell = None
            if match.group(1) and (element, field) in cells:
                cell = CELL_USE.search(body[max(0, match.start() - 64):match.start()])
            if field is None or (match.group(1) and not lent and not cell):
                line = body.count("\n", 0, match.start()) + 1
                problems.append(f"line {line}: {store} is used other than as "
                                f"{store}[authority].field")
                continue
            if (element, field) not in fields:
                line = body.count("\n", 0, match.start()) + 1
                problems.append(f"line {line}: {store}.{field} is not a field of {element}")
                continue
            region = (function, None)
            for start, end in blocks:
                if start < match.start() < end:
                    region = (function, start)
            entry = uses.setdefault((element, field), (set(), set(), set(), set()))
            entry[2].add(region)
            before = match.start() - len(cell.group(0)) if cell else match.start()
            if re.search(r"\breturn\s+$", body[max(0, before - 16):before]):
                entry[3].add(function)
            if cell:
                entry[0 if cell.group(1) == "store" else 1].add(function)
                continue
            assign = match.group(4)
            stopped_destination = match.start() in stopped_destinations
            if assign or stopped_destination or lent:
                entry[0].add(function)
            if not stopped_destination and (not assign or assign.strip() != "="):
                entry[1].add(function)
    return frozen_scan(fields, uses, problems)


def callers_of(texts, accessors):
    """The functions, in any file, that name one of `accessors`."""
    found = set()
    if not accessors:
        return found
    pattern = re.compile(r"\b(?:" + "|".join(sorted(accessors)) + r")\b")
    for text in texts.values():
        code = masked(text)
        # A plain substring test first: most files name no accessor.
        if not any(name in code for name in accessors) or not pattern.search(code):
            continue
        starts = function_starts(code)
        for match in pattern.finditer(code):
            function = "<top level>"
            header = False
            for start, end, name in starts:
                if start > match.start():
                    break
                function = name
                header = match.start() < end
            if not header:
                found.add(function)
    return found


def names(column):
    return sorted(column.split(",")) if column != "-" else []


def problems_of(texts, rows):
    """`texts`: {path: source}. `rows`: the table as dictionaries."""
    problems = []
    declared = set()
    uses = {}
    for path, text in sorted(texts.items()):
        fields, file_uses, file_problems = scan_file(masked(text))
        problems += [f"{path}: {p}" for p in file_problems]
        declared |= fields
        uses.update(file_uses)
    listed = {(row["store"], row["field"]): row for row in rows}
    if len(listed) != len(rows):
        problems.append("a store and field is listed twice")
    for key in sorted(declared):
        if key not in listed:
            problems.append(f"{key[0]}.{key[1]} has no row: say what a moved "
                            "task does to it")
    for key, row in sorted(listed.items()):
        label = f"{key[0]}.{key[1]}"
        if key not in declared:
            problems.append(f"{label} is listed but not declared; remove its row")
            continue
        if row["verdict"] not in VERDICTS or not row["reason"].strip():
            problems.append(f"{label}: verdict {row['verdict']!r} or an empty reason")
        writers, readers, regions, accessors = uses.get(key, (set(), set(), set(), set()))
        found = {"writers": sorted(writers), "readers": sorted(readers),
                 "callers": sorted(callers_of(texts, accessors)),
                 "regions": len(regions)}
        wanted = {"writers": names(row["writers"]), "readers": names(row["readers"]),
                  "callers": names(row["callers"]),
                  "regions": int(row["regions"])}
        for column, value in found.items():
            if value != wanted[column]:
                problems.append(f"{label}: {column} are now {value}, the row says "
                                f"{wanted[column]}; review the row again")
    return problems


def read_table(path):
    lines = [l for l in path.read_text().splitlines() if l and not l.startswith("#")]
    if tuple(lines[0].split("\t")) != COLUMNS:
        sys.exit(f"ERROR per-cpu-carried-fields: {path.name}'s header is not {COLUMNS}")
    rows = []
    for line in lines[1:]:
        cells = line.split("\t")
        if len(cells) != len(COLUMNS):
            sys.exit(f"ERROR per-cpu-carried-fields: bad row: {line}")
        rows.append(dict(zip(COLUMNS, cells)))
    return rows


def controls():
    """The check must refuse the shapes it exists to catch."""
    source = ("struct per_cpu S { private x: usize; }\n"
              "private let mut g: [S; KERNEL_MAX_CORES];\n"
              "fn put() { preempt_off (c) { g[c].x = 1; } }\n"
              "fn get() -> usize { preempt_off (c) { return g[c].x; } }\n")
    row = {"store": "S", "field": "x", "verdict": "cpu", "regions": "2",
           "writers": "put", "readers": "get", "callers": "-", "reason": "r"}
    if problems_of({"a": source}, [row]):
        sys.exit("ERROR per-cpu-carried-fields: control: a clean store was refused")
    if problems_of({"a": source + "// fn o() { preempt_off (c) { g[c].x = 2; } }\n"}, [row]):
        sys.exit("ERROR per-cpu-carried-fields: control: a comment was refused")
    split = source.replace("g[c].x = 1; } }",
                           "g[c].x = 1; } preempt_off (c) { g[c].x = 2; } }")
    stopped = source + ("fn stop_put(stopped: borrow MachineStopped[s]) {"
                        " stopped_store(stopped,\n   g[0].x, g[0].x); }\n")
    stopped_row = dict(row, regions="3", writers="put,stop_put", readers="get,stop_put")
    if problems_of({"a": stopped}, [stopped_row]):
        sys.exit("ERROR per-cpu-carried-fields: stopped destination and value were not distinguished")
    cell = source.replace("x: usize;", "x: ClaimCell(T);").replace("g[c].x = 1;", "let p = &g[c].x;")
    if problems_of({"a": cell}, [dict(row, readers="get,put")]):
        sys.exit("ERROR per-cpu-carried-fields: control: the address of a claim cell was refused")
    word = (source.replace("x: usize;", "x: AtomicWord;")
            .replace("g[c].x = 1;", "atomic_word_store_relaxed(&g[c].x, 1);")
            .replace("return g[c].x;", "return atomic_word_load_relaxed(&g[c].x);"))
    if problems_of({"a": word}, [row]):
        sys.exit("ERROR per-cpu-carried-fields: control: a cell's load and store were not counted")
    cases = {
        "cell lent": ({"a": word + "fn o() { preempt_off (c) { take(&g[c].x); } }\n"}, [row]),
        "new cell writer": ({"a": word + "fn o() { preempt_off (c) { atomic_word_store(&g[c].x, 1); } }\n"}, [row]),
        "new caller of a returning cell reader": ({"a": word + "fn o() -> usize { return get(); }\n"}, [row]),
        "claim cell not counted": ({"a": cell}, [row]),
        "new stopped writer": ({"a": stopped}, [row]),
        "no row": ({"a": source}, []),
        "new reader": ({"a": source + "fn o() -> usize { preempt_off (c) { return g[c].x; } }\n"}, [row]),
        "new caller of a returning reader": ({"a": source + "fn o() -> usize { return get(); }\n"}, [row]),
        "new writer": ({"a": source + "fn o() { preempt_off (c) { g[c].x = 2; } }\n"}, [row]),
        "second region in a function": ({"a": split}, [row]),
        "address": ({"a": source + "fn o() { preempt_off (c) { let p = &g[c].x; } }\n"}, [row]),
        "whole element": ({"a": source + "fn o() { preempt_off (c) { let e = g[c]; } }\n"}, [row]),
        "stale row": ({}, [row]),
        "bad verdict": ({"a": source}, [dict(row, verdict="fine")]),
        "empty reason": ({"a": source}, [dict(row, reason=" ")]),
        "twice": ({"a": source}, [row, row]),
    }
    for label, (texts, rows) in cases.items():
        if not problems_of(texts, rows):
            sys.exit(f"ERROR per-cpu-carried-fields: control '{label}' was not refused")
    return len(cases) + 5


def main():
    count = controls()
    texts = {}
    for path in kernel_tree(ROOT, "*.tkb"):
        texts[str(path.relative_to(ROOT))] = path.read_text()
    rows = read_table(TABLE)
    problems = problems_of(texts, rows)
    if problems:
        for problem in problems:
            print(f"ERROR per-cpu-carried-fields: {problem}")
        sys.exit(1)
    kept = sum(1 for row in rows if row["verdict"] == "task")
    report_pass("per-cpu-carried-fields",
                f"{len(rows)} per_cpu fields reviewed for a move between regions, "
                f"{kept} task-carried; {count} controls", files=len(texts))


if __name__ == "__main__":
    main()
