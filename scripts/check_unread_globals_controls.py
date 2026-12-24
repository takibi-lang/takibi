#!/usr/bin/env python3
"""Controls for buildcheck_unread_globals.py over a small fixture tree."""

from __future__ import annotations

import collections
import pathlib
import sys
import tempfile

from buildcheck_unread_globals import (find_unread, find_unread_fields, find_unwritten,
                                       load, load_fields, sets_by_debugger)
from pass_line import report_pass

USES = {
    "stored": [("a.tkb", 1, "atomic_store")],
    "counted": [("a.tkb", 1, "atomic_store")],
    "used": [("a.tkb", 3, "address")],
    "loaded": [("a.tkb", 1, "atomic_load")],
    "gdb_read": [("a.tkb", 1, "atomic_store")],
    "assigned": [("a.tkb", 1, "write")],
    "read_too": [("a.tkb", 1, "write"), ("a.tkb", 1, "read")],
    "unread_ring": [("a.tkb", 1, "publish_store"), ("a.tkb", 1, "cache_clean")],
    "ring": [("a.tkb", 1, "publish_store"), ("a.tkb", 1, "publish_load")],
}
GLOBALS = {name: ("a.tkb", "usize") for name in USES}
GLOBALS.update({"unused": ("a.tkb", "usize"),
                "claim": ("<builtin region>", "usize")})
EXPECTED = ["assigned", "counted", "stored", "unread_ring", "unused"]
WRITTEN_GLOBALS = {
    "never_set": ("a.tkb", "bool"),
    "only_loaded": ("a.tkb", "AtomicWord"),
    "stored_word": ("a.tkb", "AtomicWord"),
    "passed": ("a.tkb", "usize"),
    "set_here": ("a.tkb", "usize"),
    "set_by_runner": ("a.tkb", "bool"),
    "only_mentioned": ("a.tkb", "bool"),
    "array": ("a.tkb", "[u8;4]"),
    "table": ("a.tkb", "[u8;4]"),
    "element": ("a.tkb", "[usize;4]"),
    "view": ("a.tkb", "[u8;4]"),
    "given": ("a.tkb", "[u8;4]"),
    "sliced": ("a.tkb", "[u8;4]"),
    "decayed": ("a.tkb", "[u8;4]"),
    "field_read": ("a.tkb", "Fields"),
    "field_decayed": ("a.tkb", "Fields"),
    "empty_ring": ("a.tkb", "Fields"),
    "ring": ("a.tkb", "Fields"),
    "no_use": ("a.tkb", "usize"),
}
WRITTEN_USES = {
    "never_set": [("a.tkb", 1, "read")],
    "only_loaded": [("a.tkb", 1, "atomic_load")],
    "stored_word": [("a.tkb", 1, "atomic_store")],
    "passed": [("a.tkb", 3, "address")],
    "set_here": [("a.tkb", 1, "read"), ("a.tkb", 1, "write")],
    "set_by_runner": [("a.tkb", 1, "read")],
    "only_mentioned": [("a.tkb", 1, "read")],
    "array": [("a.tkb", 1, "cast")],
    "table": [("a.tkb", 1, "load")],
    "element": [("a.tkb", 1, "load")],
    "view": [("a.tkb", 1, "load")],
    "given": [("a.tkb", 7, "cast")],
    "sliced": [("a.tkb", 8, "index")],
    "decayed": [("a.tkb", 9, "read")],
    "field_read": [("a.tkb", 1, "load")],
    "field_decayed": [("a.tkb", 1, "read")],
    "empty_ring": [("a.tkb", 1, "publish_load"), ("a.tkb", 1, "cache_clean")],
    "ring": [("a.tkb", 1, "publish_store"), ("a.tkb", 1, "publish_load")],
}
WRITTEN_EXPECTED = ["element", "empty_ring", "field_read", "never_set", "only_loaded", "only_mentioned", "table", "view"]
DECLARATIONS = "name\tsetter\nset_by_runner\tscripts/run.sh\n"
# One bad row each: not a global, a global the program writes, a script that
# only mentions the name, and a script that does not exist.
BAD_DECLARATIONS = {
    "ghost\tscripts/run.sh\n": "ghost is not a global",
    "set_here\tscripts/run.sh\n": "set_here is written by the program",
    "only_mentioned\tscripts/run.sh\n": "does not set only_mentioned",
    "never_set\tscripts/absent.sh\n": "does not set never_set",
}
# Each setter shape a runner in scripts/ uses, and a shape that is not one.
SETTER_SHAPES = {
    "set *(char *)&flag = 1": True,
    "set var *(char *)&flag = 1": True,
    "    flag 1 \\": True,
    'args.elf, "flag", "1"],': True,
    "awk '$3 == \"flag\" { print $1 }'": False,
    "# flag is set by the lane": False,
}


FIELDS = ("file\tline\tstruct\tfield\thardware\treads\twrites\tqualifier\n"
          "a\t1\tS\twrite_only\tfalse\t0\t2\t-\n"
          "a\t1\tS\tread_too\tfalse\t1\t2\t-\n"
          "a\t1\tS\tliteral_only\tfalse\t0\t0\t-\n"
          "a\t1\tRegs\tdoorbell\ttrue\t0\t2\t-\n")


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "scripts").mkdir()
        (root / "scripts/p.gdb").write_text("x/4gu &gdb_read\n")
        table = root / "globals.tsv"
        table.write_text("# takibi globals\n"
                         "file\tline\tname\tv\tq\tt\tprotection\n"
                         "a\t1\tbacking\tp\t-\tT\tdma_fixed\n"
                         "a\t2\tplain\tp\t-\tT\tnone\n"
                         "# uses\nfile\tline\tname\tkind\tfunction\n"
                         "a\t3\tplain\twrite\tf\n")
        (root / "fields.tsv").write_text(FIELDS)
        fields: dict = {}
        load_fields(root / "fields.tsv", fields)
        got_fields = find_unread_fields(fields)
        if got_fields != ["a: S.write_only is never read"]:
            print(f"ERROR unread-globals controls: fields got {got_fields}",
                  file=sys.stderr)
            return 1
        loaded: dict = {}
        loaded_uses: dict = collections.defaultdict(list)
        load(table, loaded, loaded_uses)
        if list(loaded) != ["plain"] or loaded_uses["plain"] != [("a", 3, "write")]:
            print(f"ERROR unread-globals controls: load read {loaded}",
                  file=sys.stderr)
            return 1
        uses = collections.defaultdict(list, USES)
        got = [row.split(": ")[1].split()[0]
               for row in find_unread(GLOBALS, uses, root)]
        (root / "scripts/run.sh").write_text(
            "set &set_by_runner = 1\nawk only_mentioned\n")
        (root / "scripts/debugger_set_globals.tsv").write_text(DECLARATIONS)
        written = collections.defaultdict(list, WRITTEN_USES)
        got_written = [row.split(": ")[1].split()[0]
                       for row in find_unwritten(WRITTEN_GLOBALS, written, root)]
        for bad, expected in BAD_DECLARATIONS.items():
            (root / "scripts/debugger_set_globals.tsv").write_text(DECLARATIONS + bad)
            rows = find_unwritten(WRITTEN_GLOBALS, written, root)
            if not any(expected in row for row in rows):
                print(f"ERROR unread-globals controls: {bad.strip()} not refused: {rows}",
                      file=sys.stderr)
                return 1
    for line, expected in SETTER_SHAPES.items():
        if sets_by_debugger(line, "flag") != expected:
            print(f"ERROR unread-globals controls: setter shape {line!r}", file=sys.stderr)
            return 1
    if got_written != WRITTEN_EXPECTED:
        print(f"ERROR unread-globals controls: unwritten got {got_written}, "
              f"expected {WRITTEN_EXPECTED}", file=sys.stderr)
        return 1
    if got != EXPECTED:
        print(f"ERROR unread-globals controls: got {got}, expected {EXPECTED}",
              file=sys.stderr)
        return 1
    report_pass("unread-globals controls",
                f"{len(GLOBALS)} claims -- stores, whole-statement fetch_adds, "
                "assignments and unused globals are refused; a used fetch_add, "
                "a load, a real read, a gdb reader, a dma_fixed backing and "
                "a builtin are not; a scalar or word nothing writes is refused, "
                "a store, a passed address, a declared debugger set and an array "
                "passed, sliced or decayed "
                f"are not; {len(BAD_DECLARATIONS)} bad declarations and "
                f"{len(SETTER_SHAPES)} setter shapes judged",
                cases=len(GLOBALS) + len(BAD_DECLARATIONS) + len(SETTER_SHAPES))
    return 0


if __name__ == "__main__":
    sys.exit(main())
