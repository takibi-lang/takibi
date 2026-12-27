#!/usr/bin/env python3
"""Controls for check_llvm_safe_bindings.py (GitHub issues #1887, #2669)."""

import contextlib
import importlib.util
import io
import sys
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
CASES = CaseCount()


def load():
    sys.path.insert(0, str(ROOT / "scripts"))
    spec = importlib.util.spec_from_file_location(
        "check_llvm_safe_bindings", ROOT / "scripts" / "check_llvm_safe_bindings.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(checker, files=None):
    CASES.note()
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        status = checker.main(files)
    return status, out.getvalue()


CASES_SRC = [
    ("the safe module", "open Llvm\nopen Llvm_ext.Safe\nlet f t = param_types t\n", 0),
    ("a qualified upstream call", "let f t = Llvm.param_types t\n", 1),
    ("a qualified call in a comment", "(* Llvm.params f *)\nlet x = 1\n", 0),
    ("open Llvm alone", "open Llvm\nlet f t = struct_element_types t\n", 1),
    ("Llvm_ext.Safe qualified", "let f t = Llvm_ext.Safe.params t\n", 0),
    ("a code_model argument",
     "let m t = Llvm_target.TargetMachine.create ~code_model:Kernel t\n", 1),
]


def main():
    checker = load()
    status, output = run(checker)
    if status != 0:
        print(f"FAIL llvm-safe-bindings control: the repository failed\n{output}")
        return 1
    with tempfile.TemporaryDirectory() as tmp:
        for name, src, want in CASES_SRC:
            path = Path(tmp) / "case.ml"
            path.write_text(src, encoding="ascii")
            status, output = run(checker, [path])
            if (status != 0) != bool(want):
                print(f"FAIL llvm-safe-bindings control: {name}: exit {status}\n{output}")
                return 1
    report_pass("llvm-safe-bindings-controls",
                "accepts the Safe module and refuses an upstream array binding, "
                "qualified or through a bare open, and a code_model argument",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
