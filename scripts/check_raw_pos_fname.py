#!/usr/bin/env python3
"""Reject raw Lexing.pos_fname reads outside identity-preserving helpers."""

from pathlib import Path
import sys

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent

# Exact source lines are intentional: broad file/function exemptions would let
# an unrelated future read silently enter the allowlist.
ALLOWED = {
    # Initializing a location for the reserved-source check is not a raw read.
    ("lib/use_resolver.ml",
     "let source_loc = { Lexing.dummy_pos with Lexing.pos_fname = path } in"),
    ("lib/ast.ml", "match String.index_opt loc.Lexing.pos_fname '#' with"),
    ("lib/ast.ml", "| None -> loc.Lexing.pos_fname"),
    ("lib/ast.ml", "| Some i -> String.sub loc.Lexing.pos_fname 0 i"),
    ("lib/ast.ml", "let full = loc.Lexing.pos_fname in"),
    ("lib/ast.ml", "{ loc with Lexing.pos_fname = source_file_of_loc loc }"),
    ("lib/ast.ml", "{ Lexing.dummy_pos with Lexing.pos_fname = \"<compiler: \" ^ name ^ \">\" }"),
    ("lib/monomorphize.ml",
     "{ loc with Lexing.pos_fname = loc.Lexing.pos_fname ^ \"#\" ^ mangled }"),
    ("lib/types.ml",
     "String.concat \":\" [loc.Lexing.pos_fname; string_of_int loc.pos_lnum;"),
}


def violations() -> tuple[list[str], int]:
    """Return the undeclared reads and the number of files scanned."""
    found = []
    scanned = 0
    for path in sorted((ROOT / "lib").glob("*.ml")):
        scanned += 1
        relative = str(path.relative_to(ROOT))
        for number, line in enumerate(path.read_text().splitlines(), 1):
            stripped = line.strip()
            if "Lexing.pos_fname" not in stripped:
                continue
            if (relative, stripped) not in ALLOWED:
                found.append(f"{relative}:{number}: {stripped}")
    return found, scanned


def main() -> None:
    found, scanned = violations()
    if found:
        print("ERROR: raw Lexing.pos_fname access bypasses Ast.source_file_of_loc:")
        for item in found:
            print(f"  {item}")
        return_code = 1
    else:
        report_pass("raw-pos-fname",
                    f"all direct accesses across {scanned} lib/*.ml files "
                    "are identity-key helpers",
                    files=scanned)
        return_code = 0
    sys.exit(return_code)


if __name__ == "__main__":
    main()
