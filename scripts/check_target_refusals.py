#!/usr/bin/env python3
"""Every target-dependent codegen refusal is backed by a type-check decision.

GitHub issue #1578: exception_entry/exception_restore, publication records
and io_readv/io_writev were accepted by the type checker on riscv32 and then
refused in lib/llvm_gen.ml -- one as an internal "BUG". #1548 and #1557 had
fixed the same shape for other builtins one at a time. The cure each time was
one decision function (Target_info, Instr_spec or Atomic_spec) that both
lib/type_inf.ml and codegen consult, so the two stages cannot disagree.

This check makes that structure the rule. A target refusal site is a
`raise (Error ...)` in lib/llvm_gen.ml whose expression names the `triple`
or a target/architecture in its message. Each one must be backed by a
decision `<Module>.<function>` (Target_info, Instr_spec or Atomic_spec)
named within the site or the BACKING_WINDOW lines above it -- in code, or
in a `(* target-refusal: backed by Target_info.f *)` comment where the
decision is taken earlier -- and lib/type_inf.ml must reference that same
decision. The one deliberate codegen-only refusal is listed in EXCEPTIONS
with its reason; adding another means editing this file, in review.

Placement (defect-followup): category 3. The facts are OCaml source text of
the compiler (which function a refusal consults), not Takibi syntax or
semantics, and the rule is a repository convention over the compiler's own
structure. Strength: lexical. A decision named nearby but not actually
deciding the refusal would pass; the Alcotest riscv32 cases (#1557, #1578)
check the behaviour itself.
"""

from __future__ import annotations

import pathlib
import re
import sys

from pass_line import report_pass


ROOT = pathlib.Path(__file__).resolve().parents[1]
BACKING_WINDOW = 10
TARGET_WORDS = re.compile(
    r"\btriple\b|for target|on target|\btarget '|AArch64|AMD64|x86|RISC-V|riscv",
)
DECISION = re.compile(r"\b(Target_info|Instr_spec|Atomic_spec)\.([a-z_][A-Za-z0-9_']*)")
# Codegen-only refusals that are deliberate. Key: a substring of the site;
# value: why the type checker does not decide it.
EXCEPTIONS = {
    "needs the A extension": (
        "#1548: RV32 atomics need +a in --features; the features are a "
        "codegen option the type checker does not see, and the refusal is "
        "a clear user-facing error, not an internal BUG"),
    "needs the Zicbom extension": (
        "#1867: RV32 DMA cache maintenance needs +zicbom in --features; "
        "like +a, a codegen option the type checker does not see"),
    "no MMX, SSE, AVX or x87 code": (
        "#2669: a --features request that an AMD64 kernel target turns off; "
        "like +a, it judges the command line, not the program"),
}


def raise_spans(lines: list[str]) -> list[tuple[int, int]]:
    """(start, end) line indices of each `raise (Error` expression."""
    spans = []
    for i, line in enumerate(lines):
        col = line.find("raise (Error")
        if col < 0:
            continue
        depth = 0
        in_string = False
        j = i
        k = col + len("raise ")
        done = False
        while j < len(lines) and not done:
            text = lines[j]
            while k < len(text):
                ch = text[k]
                if in_string:
                    if ch == "\\":
                        k += 1
                    elif ch == '"':
                        in_string = False
                elif ch == '"':
                    in_string = True
                elif ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
                    if depth == 0:
                        done = True
                        break
                k += 1
            if not done:
                j += 1
                k = 0
        spans.append((i, min(j, len(lines) - 1)))
    return spans


def check(llvm_gen: str, type_inf: str) -> tuple[list[str], int, int, int]:
    lines = llvm_gen.splitlines()
    errors = []
    sites = backed = excepted = 0
    for start, end in raise_spans(lines):
        site = "\n".join(lines[start:end + 1])
        if not TARGET_WORDS.search(site):
            continue
        sites += 1
        if any(key in site for key in EXCEPTIONS):
            excepted += 1
            continue
        window = "\n".join(lines[max(0, start - BACKING_WINDOW):end + 1])
        decisions = {f"{m}.{f}" for m, f in DECISION.findall(window)}
        consulted = sorted(d for d in decisions
                           if re.search(re.escape(d) + r"\b", type_inf))
        if consulted:
            backed += 1
            continue
        detail = (f"names {', '.join(sorted(decisions))}, which "
                  "lib/type_inf.ml never consults") if decisions else \
                 "names no Target_info/Instr_spec/Atomic_spec decision"
        errors.append(
            f"lib/llvm_gen.ml:{start + 1}: target refusal is codegen-only "
            f"({detail}); decide it in Target_info and reject it in "
            "type_inf.ml too (#1578), or list it in EXCEPTIONS with a reason")
    return errors, sites, backed, excepted


def main() -> int:
    if sys.argv[1:]:
        print(f"usage: {pathlib.Path(sys.argv[0]).name}", file=sys.stderr)
        return 2
    llvm_gen = (ROOT / "lib/llvm_gen.ml").read_text(encoding="ascii")
    type_inf = (ROOT / "lib/type_inf.ml").read_text(encoding="ascii")
    errors, sites, backed, excepted = check(llvm_gen, type_inf)
    for error in errors:
        print(f"FAIL target-refusals: {error}", file=sys.stderr)
    if errors:
        return 1
    report_pass(
        "target-refusals",
        f"{sites} target-dependent codegen refusals: {backed} backed by a "
        f"decision type_inf.ml also consults, {excepted} listed exception",
        sites=sites, backed=backed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
