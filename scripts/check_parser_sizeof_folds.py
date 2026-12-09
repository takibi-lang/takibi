#!/usr/bin/env python3
"""Keep the parser's type-position sizeof folds on the checked path (#1249).

Usage: check_parser_sizeof_folds.py

The parser folds a concrete `sizeof(T)` in an array length or refinement
bound to a literal. Code generation compares each fold with the LLVM ABI
size, but only folds made through `Type_layout.fold_parser_sizeof` are
recorded for that comparison. A grammar action that called
`Type_layout.sizeof_type` (or any other `sizeof_type`) directly would fold
silently and escape the check.

Refused: any `sizeof_type` token in a lib/*.mly file; a `SIZEOF` grammar
production whose action neither calls `Type_layout.fold_parser_sizeof` nor
builds an unfolded `SizeOf` expression node (which type inference decides
and code generation checks separately).
Every run also checks its controls: a copy of the grammar with one fold changed to a direct
`Type_layout.sizeof_type` call, and a copy with the fold call dropped from
one SIZEOF production, must each be refused.

The generic counterpart, `sizeof(T)` folded once T is bound, lives in
lib/monomorphize.ml: its symbolic `ASSizeof` arm must fold through
`Type_layout.fold_instantiated_sizeof`, and that file may not call
`sizeof_type` at all. A copy with the arm changed to a direct call must be
refused.

Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
FOLD = "Type_layout.fold_parser_sizeof"
DIRECT = re.compile(r"\bsizeof_type\b")
EXPRESSION_NODE = re.compile(r"\bdesc\s*=\s*SizeOf\b")
# A SIZEOF production: `SIZEOF LPAREN t = type_expr RPAREN`
# followed by its action, up to the next production or rule.
PRODUCTION = re.compile(
    r"\|\s*SIZEOF\s+LPAREN\s+\w+\s*=\s*type_expr\s+RPAREN(?P<action>.*?)(?=\n\s*\||\n\S|\Z)",
    re.S)


def strip_comments(text):
    # OCaml/Menhir comments may nest; remove them so prose that names the
    # functions is neither a finding nor a false pass.
    out, depth, i = [], 0, 0
    while i < len(text):
        if text.startswith("(*", i):
            depth += 1
            i += 2
        elif depth and text.startswith("*)", i):
            depth -= 1
            i += 2
        else:
            if not depth:
                out.append(text[i])
            i += 1
    return "".join(out)


def problems(name, text):
    code = strip_comments(text)
    found = []
    for match in DIRECT.finditer(code):
        line = code.count("\n", 0, match.start()) + 1
        found.append(f"{name}: direct sizeof_type call bypasses {FOLD} (code line {line})")
    productions = list(PRODUCTION.finditer(code))
    for match in productions:
        action = match.group("action")
        if FOLD not in action and not EXPRESSION_NODE.search(action):
            line = code.count("\n", 0, match.start()) + 1
            found.append(f"{name}: SIZEOF production does not fold through {FOLD} (code line {line})")
    return found, len(productions)


INSTANTIATED = "Type_layout.fold_instantiated_sizeof"
ASSIZEOF_ARM = re.compile(r"\|\s*ASSizeof\s+\w+\s*->(?P<arm>.*?)(?=\n\s*\|)", re.S)


def monomorphize_problems(text):
    code = strip_comments(text)
    found = [f"monomorphize.ml: direct sizeof_type call bypasses {INSTANTIATED}"
             for _ in DIRECT.finditer(code)]
    arms = list(ASSIZEOF_ARM.finditer(code))
    folding = [arm for arm in arms if INSTANTIATED in arm.group("arm")]
    if not folding:
        found.append(f"monomorphize.ml: no ASSizeof arm folds through {INSTANTIATED}")
    return found, len(folding)


def main():
    controls = True
    if sys.argv[1:]:
        print(__doc__, file=sys.stderr)
        return 1
    grammars = sorted((ROOT / "lib").glob("*.mly"))
    failures, total = [], 0
    for path in grammars:
        text = path.read_text()
        found, count = problems(path.name, text)
        failures += found
        total += count
        if controls and count:
            direct = text.replace(FOLD, "Type_layout.sizeof_type", 1)
            dropped = text.replace(FOLD + " $symbolstartpos t", "8", 1)
            for label, planted in (("direct call", direct), ("dropped fold", dropped)):
                if planted == text or not problems(path.name, planted)[0]:
                    failures.append(f"{path.name}: control '{label}' was not refused")
    mono_path = ROOT / "lib" / "monomorphize.ml"
    mono_text = mono_path.read_text()
    found, mono_arms = monomorphize_problems(mono_text)
    failures += found
    planted = mono_text.replace(INSTANTIATED + " (", "Type_layout.sizeof_type Lexing.dummy_pos (", 1)
    if planted == mono_text or not monomorphize_problems(planted)[0]:
        failures.append("monomorphize.ml: control 'direct call' was not refused")
    if failures:
        for failure in failures:
            print(f"FAIL parser-sizeof-folds: {failure}", file=sys.stderr)
        return 1
    report_pass(
        "parser-sizeof-folds",
        f"{total} SIZEOF productions in {len(grammars)} grammar(s) fold through {FOLD} or build a SizeOf expression node"
        + f"; {mono_arms} monomorphization ASSizeof fold(s) through {INSTANTIATED}"
        + "; planted direct and dropped folds refused",
        productions=total, grammars=len(grammars), monomorphize_arms=mono_arms)
    return 0


if __name__ == "__main__":
    sys.exit(main())
