#!/usr/bin/env python3
"""Refuse the upstream LLVM bindings that are wrong: the array bindings that
corrupt the heap when empty (GitHub issue #1887) and the code model argument
that selects another model (GitHub issue #2669).

The LLVM 20 OCaml bindings build an array result with
caml_alloc_tuple_uninit(n), which calls caml_alloc_small(0, 0) for an empty
one. A zero-size minor block is invalid in OCaml 5; the compiler later
segfaulted in a GC stack scan, only when the heap timing lined up.
lib/llvm_ext.ml's Safe module re-binds the functions the compiler uses with
a valid empty array. This check keeps the upstream names out of lib/, bin/
and test/: a qualified `Llvm.<name>` is refused, and a file that opens
Llvm must also open Llvm_ext.Safe so the bare names resolve to it.

The OCaml type CodeModel.t lacks LLVM's Tiny, which the C enum has before
Small, so TargetMachine.create's ~code_model passes the model one place
earlier: Kernel arrives as Small. Any use of the argument is refused; a
target that needs a model gets a stub as Llvm_ext.set_kernel_code_model.
"""

from __future__ import annotations

import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parents[1]
DIRS = ("lib", "bin", "test")
# Every upstream binding built on caml_alloc_tuple_uninit.
NAMES = ("param_types", "struct_element_types", "subtypes", "indices",
         "get_mdnode_operands", "get_namedmd", "function_attrs", "params",
         "basic_blocks", "call_site_attrs")
QUALIFIED = re.compile(r"\bLlvm\s*\.\s*(" + "|".join(NAMES) + r")\b")
CODE_MODEL = re.compile(r"[~?]code_model\b")
OPEN_LLVM = re.compile(r"^\s*open\s+Llvm\s*$", re.M)
OPEN_SAFE = re.compile(r"^\s*open\s+Llvm_ext\s*\.\s*Safe\s*$", re.M)
COMMENT = re.compile(r"\(\*.*?\*\)", re.DOTALL)


def blank_comments(text: str) -> str:
    return COMMENT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)


def default_files() -> list[pathlib.Path]:
    return [p for d in DIRS for p in sorted((ROOT / d).glob("*.ml"))]


def scan(path: pathlib.Path, text: str) -> list[str]:
    code = blank_comments(text)
    errors = []
    for number, line in enumerate(code.split("\n"), 1):
        for match in QUALIFIED.finditer(line):
            errors.append(
                f"{path.name}:{number}: Llvm.{match.group(1)} returns an "
                f"invalid zero-size block when empty (#1887); use "
                f"Llvm_ext.Safe.{match.group(1)}, adding it there if missing")
        if CODE_MODEL.search(line):
            errors.append(
                f"{path.name}:{number}: the OCaml binding's code_model selects "
                f"another code model than the one named (#2669); set it "
                f"through a stub as Llvm_ext.set_kernel_code_model")
    if OPEN_LLVM.search(code) and not OPEN_SAFE.search(code):
        errors.append(f"{path.name}: opens Llvm without Llvm_ext.Safe, so "
                      f"bare array bindings resolve upstream (#1887)")
    return errors


def main(files: list[pathlib.Path] | None = None) -> int:
    files = default_files() if files is None else files
    errors = []
    for path in files:
        errors.extend(scan(path, path.read_text(encoding="ascii")))
    if errors:
        for error in errors:
            print(f"ERROR llvm-safe-bindings: {error}", file=sys.stderr)
        return 1
    report_pass("llvm-safe-bindings",
                f"{len(files)} OCaml sources reach LLVM's array bindings only "
                f"through Llvm_ext.Safe and pass no code_model", files=len(files))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
