#!/usr/bin/env python3
"""Planted controls for check_target_refusals.py (GitHub issue #1578).

A new codegen-only target refusal, one backed by a decision the type checker
never consults, and an architecture-only BUG string must each be refused;
the maintained tree, a non-target refusal and the listed +a exception must
be accepted.
"""

from __future__ import annotations

import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import check_target_refusals as checker  # noqa: E402
from pass_line import report_pass  # noqa: E402


ROOT = pathlib.Path(__file__).resolve().parents[1]

PLANTS_REFUSED = {
    "codegen-only refusal": '''
let gen_new_builtin () =
  let triple = target_triple !the_module in
  raise (Error (Printf.sprintf
    "new_builtin is not implemented for target '%s'" triple))
''',
    "decision type_inf never consults": '''
let gen_new_builtin () =
  match Target_info.planted_only_in_codegen (target_triple !the_module) with
  | Ok () -> ()
  | Error _ -> raise (Error (Printf.sprintf "no lowering for target '%s'" "x"))
''',
    "architecture-only BUG": '''
let gen_new_decl () =
  raise (Error "BUG: new_decl codegen reached for a non-AArch64 target")
''',
}

PLANTS_ACCEPTED = {
    "non-target refusal": '''
let gen_other () = raise (Error "slice_copy lengths differ")
''',
    "listed +a exception": '''
let gen_atomic name triple =
  raise (Error (Printf.sprintf
    "%s on target '%s' needs the A extension (+a in --features)" name triple))
''',
}


def main() -> int:
    llvm_gen = (ROOT / "lib/llvm_gen.ml").read_text(encoding="ascii")
    type_inf = (ROOT / "lib/type_inf.ml").read_text(encoding="ascii")
    failures = []
    errors, base_sites, _, _ = checker.check(llvm_gen, type_inf)
    if errors:
        failures.append(f"maintained tree refused: {errors}")
    for name, plant in PLANTS_REFUSED.items():
        errors, _, _, _ = checker.check(llvm_gen + plant, type_inf)
        if len(errors) != 1:
            failures.append(f"{name}: expected one refusal, got {errors}")
    for name, plant in PLANTS_ACCEPTED.items():
        errors, _, _, _ = checker.check(llvm_gen + plant, type_inf)
        if errors:
            failures.append(f"{name}: expected acceptance, got {errors}")
    for failure in failures:
        print(f"FAIL target-refusals-controls: {failure}", file=sys.stderr)
    if failures:
        return 1
    report_pass(
        "target-refusals-controls",
        f"{len(PLANTS_REFUSED)} planted codegen-only refusals refused; "
        f"{len(PLANTS_ACCEPTED)} non-target or listed sites and the real "
        f"tree ({base_sites} sites) accepted",
        refused=len(PLANTS_REFUSED), sites=base_sites)
    return 0


if __name__ == "__main__":
    sys.exit(main())
