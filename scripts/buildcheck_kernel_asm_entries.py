#!/usr/bin/env python3
"""Keep the kernel's declared assembly entry points equal to what assembly calls.

GitHub issue #540. The unused-function check sees only calls between Takibi
functions. A function that kernel assembly reaches by name -- `bl
kernel_syscall_dispatch` in user_entry.S -- has no Takibi caller, so the
Makefile declares it with `--external-entry`. A hand-written list drifts both
ways. A new branch target missing from it makes the whole call tree below it
look dead. A name left behind after the assembly stops calling it keeps a dead
function alive. This derives the set from the `.S` files and compares it with
the Makefile's KERNEL_ASM_ENTRIES, and for the AMD64 assembly (#2778), which
only that image links, with KERNEL_AMD64_ASM_ENTRIES.

Usage: buildcheck_kernel_asm_entries.py [QEMU_SIGNATURES RPI5_SIGNATURES AMD64_SIGNATURES]
"""

import re
import sys
import tempfile
from pathlib import Path

from buildcheck_frame_api import read_signatures
from pass_line import report_pass
from source_scan import function_header, kernel_tree

ROOT = Path(__file__).resolve().parent.parent

# The operand that names a symbol: a branch, an address formation, or a
# literal-pool load. Only names that are also Takibi functions count.
OPERAND = re.compile(
    r"^\s*(?:bl|b|adr|adrp|ldr)\s+(?:x[0-9]+,\s*)?=?([A-Za-z_][A-Za-z0-9_]*)",
    re.M)
# The same for AT&T x86-64: a call or jump, an address in an immediate, a
# RIP-relative operand or a data word.
AMD64_OPERAND = re.compile(
    r"^\s*(?:\d+:\s*)?(?:(?:call|jmp|j[a-z]{1,3})q?\s+|(?:mov|movabs|push)[lq]?\s+\$"
    r"|lea[lq]?\s+|\.quad\s+)([A-Za-z_][A-Za-z0-9_]*)",
    re.M)
AMD64_ASSEMBLY = Path("kernel/arch/amd64")
FUNCTION = function_header()
VARIABLE = "KERNEL_ASM_ENTRIES"
AMD64_VARIABLE = "KERNEL_AMD64_ASM_ENTRIES"


def entries_pattern(variable: str) -> re.Pattern:
    return re.compile(rf"^{variable}\s*:=((?:.*\\\n)*.*)$", re.M)


# A standalone QEMU fixture with its own entry and link (GitHub issue #713);
# it is never linked into either kernel, so its entry is not a kernel one.
STANDALONE = Path("kernel/tests/debug_return_abi")
# The assembly of an EL0 program, which no kernel links (GitHub issue #2373):
# what it calls is an entry of that program's own compile (KERNEL_EL0_COMPILE).
EL0_ASSEMBLY = Path("kernel/arch/arm64/kernel/user_payload_asm.S")


def sources(root: Path, suffix: str) -> list[Path]:
    return sorted(path for path in kernel_tree(root, f"*{suffix}")
                  if root / STANDALONE not in path.parents and
                  path != root / EL0_ASSEMBLY)


def takibi_functions(root: Path, signatures) -> set[str]:
    by_file: dict[str, set[str]] = {}
    for relative, name, _, _ in signatures:
        by_file.setdefault(relative, set()).add(name)

    functions = set()
    for path in sources(root, ".tkb"):
        names = by_file.get(path.relative_to(root).as_posix())
        if names is None:
            # Standalone programs and fixtures may be outside both normal
            # kernel closures. Keep the old source check for those files.
            names = FUNCTION.findall(path.read_text(errors="replace"))
        functions.update(names)
    return functions


def assembly_targets(texts: list[str], functions: set[str],
                     operand: re.Pattern = OPERAND) -> set[str]:
    return {name for text in texts for name in operand.findall(text)
            if name in functions}


def makefile_entries(makefile: str, variable: str = VARIABLE) -> set[str] | None:
    match = entries_pattern(variable).search(makefile)
    if match is None:
        return None
    return set(match.group(1).replace("\\\n", " ").split())


def problems(makefile: str, functions: set[str], asm: list[str],
             variable: str = VARIABLE, operand: re.Pattern = OPERAND) -> list[str]:
    declared = makefile_entries(makefile, variable)
    if declared is None:
        return [f"Makefile no longer defines {variable}"]
    targets = assembly_targets(asm, functions, operand)
    result = []
    for name in sorted(targets - declared):
        result.append(f"kernel assembly calls {name} by name, and "
                      f"{variable} does not declare it, so everything "
                      "only it reaches would be reported unused")
    for name in sorted(declared - targets):
        result.append(f"{variable} declares {name}, and no kernel "
                      "assembly names it, so it could keep a dead function "
                      "alive")
    return result


def direction_controls(makefile: str, functions: set[str], asm: list[str],
                       variable: str, operand: re.Pattern) -> str | None:
    """The comparison has to notice both directions."""
    declared = sorted(makefile_entries(makefile, variable) or ())
    if not declared:
        return f"{variable} is empty"
    block = entries_pattern(variable).search(makefile).group(0)
    name, _, value = block.partition(":=")
    dropped = makefile.replace(
        block, name + ":=" + re.sub(rf"\b{re.escape(declared[0])}\b", "", value, count=1), 1)
    if not problems(dropped, functions, asm, variable, operand):
        return f"dropping a declared entry of {variable} passed"
    added = makefile.replace(f"\n{variable} :=",
                             f"\n{variable} := no_such_takibi_entry", 1)
    if not problems(added, functions, asm, variable, operand):
        return f"a stale declared entry of {variable} passed"
    return None


def inventory_controls():
    # The covered file need not supply a readable function definition here.
    # The uncovered file does, and a standalone source/fact must stay out.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        kernel = root / "kernel"
        standalone = root / STANDALONE
        standalone.mkdir(parents=True)
        (kernel / "covered.tkb").write_text("", encoding="ascii")
        (kernel / "uncovered.tkb").write_text(
            "fn uncovered_target() {}\n", encoding="ascii")
        (standalone / "standalone.tkb").write_text(
            "fn standalone_target() {}\n", encoding="ascii")
        signatures = [
            ("kernel/covered.tkb", "covered_target", False, "void"),
            ((STANDALONE / "standalone.tkb").as_posix(),
             "standalone_target", False, "void"),
        ]
        return takibi_functions(root, signatures) == {"covered_target", "uncovered_target"}


def main(argv) -> int:
    if len(argv) not in (0, 3):
        sys.exit("usage: buildcheck_kernel_asm_entries.py "
                 "[QEMU_SIGNATURES RPI5_SIGNATURES AMD64_SIGNATURES]")
    signatures = []
    for path in argv:
        rows = list(read_signatures(path))
        if not rows:
            raise ValueError(f"{path}: no source signatures")
        signatures.extend(rows)

    makefile = (ROOT / "Makefile").read_text(encoding="utf-8")
    functions = takibi_functions(ROOT, signatures)
    amd64 = [path for path in sources(ROOT, ".S")
             if path.relative_to(ROOT).is_relative_to(AMD64_ASSEMBLY)]
    sets = [
        (VARIABLE, OPERAND, functions,
         [path for path in sources(ROOT, ".S") if path not in amd64]),
        (AMD64_VARIABLE, AMD64_OPERAND, functions, amd64),
    ]
    declared = files = 0
    for variable, operand, names, paths in sets:
        asm = [path.read_text(errors="replace") for path in paths]
        found = problems(makefile, names, asm, variable, operand)
        if found:
            for problem in found:
                print(f"ERROR kernel-asm-entries: {problem}")
            return 1
        failed = direction_controls(makefile, names, asm, variable, operand)
        if failed:
            print(f"ERROR kernel-asm-entries: {failed}")
            return 1
        declared += len(makefile_entries(makefile, variable))
        files += len(paths)

    if not inventory_controls():
        print("ERROR kernel-asm-entries: source inventory controls failed")
        return 1

    report_pass("kernel-asm-entries",
                f"{declared} Takibi functions named by kernel assembly "
                "are exactly the Makefile's declared entries; "
                "entry and inventory controls passed",
                entries=declared, assembly_files=files)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError) as error:
        sys.exit(f"ERROR kernel-asm-entries: {error}")
