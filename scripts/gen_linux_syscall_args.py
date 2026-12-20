#!/usr/bin/env python3
"""Generate kernel/LINUX_SYSCALL_ARGS.tsv from a Linux source tree.

GitHub issue #1904 (prevention for #1893): the dispatcher's argument
bindings are compared against Linux's own argument order, which this script
reads from the headers rather than from anyone's memory:

- numbers and entry points: include/uapi/asm-generic/unistd.h, the table
  arm64 uses for its native (lp64) syscalls. `__SC_COMP(n, native, compat)`,
  `__SC_3264(n, 32bit, 64bit)` and `__SC_COMP_3264(n, 32, 64, compat)` give
  the 64-bit native entry point.
- argument names and order: the `asmlinkage long sys_X(...)` prototype in
  `SYSCALL_DEFINEn(X, ...)` definition (arm64's own first, then the generic
  tree), else the `asmlinkage long sys_X(...)` prototype in
  include/linux/syscalls.h, which sometimes names only types.

Usage: gen_linux_syscall_args.py <linux-src> [--check]
With --check, the committed table must equal the generated one. The table is
committed so the build check runs on machines without a Linux tree.
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLE = ROOT / "kernel" / "LINUX_SYSCALL_ARGS.tsv"
HEADER = "# number\tname\tentry\targuments (x0..x5)\tsource\n"

DEFINE_RE = re.compile(r"^#define __NR(?:3264)?_(\w+)\s+(\d+)\s*$", re.M)
ENTRY_RE = re.compile(r"^__(SYSCALL|SC_COMP|SC_3264|SC_COMP_3264)\(__NR(?:3264)?_(\w+),\s*([^)]*)\)", re.M)
PROTO_RE = re.compile(r"asmlinkage\s+long\s+(sys_\w+)\s*\(([^;]*?)\)\s*;", re.S)
DEFINE_N_RE = re.compile(r"(?<![A-Z_0-9])SYSCALL_DEFINE(\d)\((\w+)((?:,[^,)]+,\s*\w+)*)\)", re.S)


def param_name(param: str) -> str:
    param = re.sub(r"\[\s*\]", "", param).strip()
    match = re.search(r"(\w+)\s*$", param)
    return match.group(1) if match else ""


def definitions(src: pathlib.Path) -> dict:
    """sys_X -> (argument names, where), from SYSCALL_DEFINEn: arm64's own
    first, then the generic tree (other arches and compat entries skipped).
    The definition always names its arguments; the syscalls.h prototype,
    the fallback, sometimes gives only types (sys_bind)."""
    out = {}
    files = sorted((src / "arch/arm64").rglob("*.c"))
    files += sorted(f for f in src.rglob("*.c")
                    if not f.relative_to(src).parts[0] in ("arch", "tools", "samples"))
    for file in files:
        text = file.read_text(errors="replace")
        if "SYSCALL_DEFINE" not in text:
            continue
        for m in DEFINE_N_RE.finditer(text):
            parts = [p.strip() for p in m.group(3).split(",")[1:]]
            names = parts[1::2]
            line = text.count("\n", 0, m.start()) + 1
            out.setdefault("sys_" + m.group(2),
                           (names, f"{file.relative_to(src)}:{line}"))
    path = "include/linux/syscalls.h"
    text = (src / path).read_text()
    for m in PROTO_RE.finditer(text):
        body = " ".join(m.group(2).split())
        names = [] if body in ("", "void") else [param_name(p) for p in body.split(",")]
        line = text.count("\n", 0, m.start()) + 1
        out.setdefault(m.group(1), (names, f"{path}:{line}"))
    return out


def generate(src: pathlib.Path) -> str:
    path = "include/uapi/asm-generic/unistd.h"
    text = (src / path).read_text()
    numbers = {name: int(n) for name, n in DEFINE_RE.findall(text)}
    protos = definitions(src)
    rows = {}
    for m in ENTRY_RE.finditer(text):
        kind, name, args = m.group(1), m.group(2), [a.strip() for a in m.group(3).split(",")]
        entry = args[0] if kind in ("SYSCALL", "SC_COMP") else args[1]
        if name not in numbers or entry not in protos:
            continue
        names, where = protos[entry]
        rows[numbers[name]] = f"{numbers[name]}\t{name}\t{entry}\t{','.join(names) or '-'}\t{where}\n"
    return HEADER + "".join(rows[n] for n in sorted(rows))


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    table = generate(pathlib.Path(sys.argv[1]))
    if "--check" in sys.argv[2:]:
        if TABLE.read_text() != table:
            print(f"{TABLE.relative_to(ROOT)} differs from the table generated from {sys.argv[1]}")
            return 1
        print(f"{TABLE.relative_to(ROOT)} matches {sys.argv[1]}")
        return 0
    TABLE.write_text(table)
    return 0


if __name__ == "__main__":
    sys.exit(main())
