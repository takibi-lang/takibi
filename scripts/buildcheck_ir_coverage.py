#!/usr/bin/env python3
"""Every function lowers to the common IR (GitHub issue #2133).

`takibi --require-ir --facts DIR` refuses a function or a global that the
common IR cannot express, and writes DIR/ir-coverage.tsv
(docs/COMMON_IR.md). That refusal is the rule. This check makes sure that the
rule was applied to each program, to all of it, and to its present sources:

- a missing table fails: the compile ran without --require-ir, or stopped;
- a row that is not `lowered` fails;
- a table of other sources fails: it ends with the MD5 of every source file
  that the compile read, and each must be the file's MD5 now;
- a table that does not list the functions of the same compile's
  callgraph.tsv, no more and no less, fails.

  buildcheck_ir_coverage.py FACTS_DIR[:CALLGRAPH] ...
  buildcheck_ir_coverage.py --control TAKIBI    planted faults, end to end

CALLGRAPH names the call graph when it is not FACTS_DIR/callgraph.tsv. Paths
in a table are relative to the directory the compile ran in, which is the
current one.
"""

from __future__ import annotations

import hashlib
import pathlib
import subprocess
import sys
import tempfile

from pass_line import report_pass

HEADER = "function\tfile\tdefined\tstatus\tat\tconstruct"
SOURCES = "# sources"


def read_table(path):
    """(rows, sources), or a string that says what is wrong with the file."""
    try:
        lines = path.read_text().splitlines()
    except FileNotFoundError:
        return "missing; the compile ran without --require-ir, or it failed"
    if not lines or lines[0] != HEADER or SOURCES not in lines:
        return "malformed or cut short"
    mark = lines.index(SOURCES)
    rows = [line.split("\t") for line in lines[1:mark]]
    sources = [line.split("\t") for line in lines[mark + 1:]]
    if any(len(row) != 6 for row in rows) or any(len(s) != 2 for s in sources):
        return "malformed row"
    if not sources:
        return "names no source file"
    return rows, sources


def call_graph_functions(path):
    """The (file, line) of each function definition; None if unreadable."""
    try:
        lines = path.read_text().splitlines()
    except FileNotFoundError:
        return None
    header = next((line for line in lines if not line.startswith("#")), "")
    if header.split("\t")[:2] != ["file", "line"]:
        return None
    body = lines[lines.index(header) + 1:]
    return {tuple(line.split("\t")[:2]) for line in body}


def digest(source, seen):
    if source not in seen:
        try:
            seen[source] = hashlib.md5(pathlib.Path(source).read_bytes()).hexdigest()
        except OSError:
            seen[source] = None
    return seen[source]


def problems_of(argument, seen):
    """(problems, number of functions) of one program."""
    directory, _, graph = argument.partition(":")
    table = pathlib.Path(directory) / "ir-coverage.tsv"
    graph = pathlib.Path(graph) if graph else pathlib.Path(directory) / "callgraph.tsv"
    read = read_table(table)
    if isinstance(read, str):
        return [f"{table}: {read}"], 0
    rows, sources = read
    out = [f"{table}: {file}:{at}: {name} has no common IR: {construct}"
           for name, file, _, status, at, construct in rows if status != "lowered"]
    out += [f"{table}: stale: {source} is not the file that was compiled"
            for md5, source in sources if digest(source, seen) != md5]
    listed = {(file, defined.split(":")[0]) for _, file, defined, *_ in rows}
    expected = call_graph_functions(graph)
    if expected is None:
        out.append(f"{graph}: missing or malformed, so the functions cannot be compared")
    else:
        out += [f"{table}: does not list the function at {f}:{n}"
                for f, n in sorted(expected - listed)]
        out += [f"{table}: lists {f}:{n}, which {graph} does not have"
                for f, n in sorted(listed - expected)
                if not any(r[0].startswith("global ") and (r[1], r[2].split(":")[0]) == (f, n)
                           for r in rows)]
    return out, len({row[0] for row in rows})


def control(takibi):
    takibi = str(pathlib.Path(takibi).resolve())
    with tempfile.TemporaryDirectory(prefix="ir-coverage-control-") as tmp:
        root = pathlib.Path(tmp)
        source, facts = root / "a.tkb", root / "facts"
        table = facts / "ir-coverage.tsv"
        good = "fn helper(n: usize) -> usize { return n; }\n" \
               "fn main() -> i32 { return helper(0) as i32; }\n"

        def compile_(*flags):
            return subprocess.run(
                [takibi, str(source), "--external-entry", "main", "--facts",
                 str(facts), "-o", str(root / "a.o"), *flags],
                capture_output=True, text=True)

        refused = []

        def expect(what, wanted):
            found, _ = problems_of(str(facts), {})
            if not any(wanted in p for p in found):
                raise SystemExit(f"FAIL ir-coverage-control: {what} passed: {found}")
            refused.append(what)

        def fresh():
            source.write_text(good)
            done = compile_("--require-ir")
            found, count = problems_of(str(facts), {})
            if done.returncode or found or count != 2:
                raise SystemExit("FAIL ir-coverage-control: the good program is "
                                 f"refused: {done.stderr} {found}")

        fresh()
        # The compiler itself refuses, and the table names the function.
        done = compile_("--require-ir", "--internal-ir-fault", "helper")
        if done.returncode != 1 or "function 'helper' has no common IR" not in done.stderr:
            raise SystemExit("FAIL ir-coverage-control: a function without a "
                             f"lowering compiled: {done.returncode} {done.stderr}")
        expect("an unsupported row", "helper has no common IR")
        # An older table does not survive a compile that does not write one.
        fresh()
        if compile_().returncode:
            raise SystemExit("FAIL ir-coverage-control: compile without --require-ir failed")
        expect("a compile without --require-ir", "missing")
        fresh()
        source.write_text("fn main( {\n")
        if compile_("--require-ir").returncode == 0:
            raise SystemExit("FAIL ir-coverage-control: a syntax error compiled")
        expect("a failed compile", "missing")
        # A table that was kept while its source changed.
        fresh()
        source.write_text(good + "// changed\n")
        expect("a stale table", "stale")
        # A function that the table leaves out, and a table cut short.
        fresh()
        text = table.read_text()
        table.write_text("".join(line for line in text.splitlines(True)
                                 if not line.startswith("helper\t")))
        expect("an omitted function", "does not list the function")
        table.write_text(text[:text.index(SOURCES)])
        expect("a table cut short", "cut short")
    report_pass("ir-coverage-control",
                "refused: " + ", ".join(refused), refused=len(refused))


def main(argv):
    if len(argv) == 2 and argv[0] == "--control":
        control(argv[1])
        return 0
    if not argv or argv[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    seen, found, functions = {}, [], 0
    for argument in argv:
        problems, count = problems_of(argument, seen)
        found += problems
        functions += count
    for problem in found[:40]:
        print(f"FAIL ir-coverage: {problem}", file=sys.stderr)
    if len(found) > 40:
        print(f"FAIL ir-coverage: and {len(found) - 40} more", file=sys.stderr)
    if found:
        return 1
    report_pass("ir-coverage", f"all {functions} functions of {len(argv)} program(s) lower to the common IR",
                programs=len(argv), functions=functions)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
