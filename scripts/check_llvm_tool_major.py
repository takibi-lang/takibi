#!/usr/bin/env python3
"""GitHub issue #1599: every versioned LLVM tool name uses the declared major.

After the LLVM 20 move (#1597) five scripts still called the LLVM 19 addr2line.
The local allcheck passed because the host still had LLVM 19; CI, which
installs only 20, failed. This check finds every versioned LLVM name --
`llvm-<tool>-N`, `/usr/lib/llvm-N`, `clang-N`, `ld.lld-N`, `lld-N`,
`llc-N`, `opt-N`, `FileCheck-N`, the opam `llvm.N-static` -- in the tracked
files under scripts/, lib/, bin/, test/, .github/, .devcontainer/ and the
Makefile, and refuses any N other than the declared major, with file:line.

The declared major is the one the toolchain already pins (#1596): the
`llvm.N-static` opam package in .devcontainer/devcontainer.json. No second
copy of the number is kept here.

HISTORICAL lists the names allowed to carry another major, each with its
reason. An entry that matches no line is itself refused, so the list
cannot outlive its line.

Planted controls: a stale -19 name is refused, a matching -20 name is
accepted, and a listed historical line is accepted.
"""
import re
import subprocess
import sys
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
DECLARATION = ".devcontainer/devcontainer.json"
DECL_RE = re.compile(r"\bllvm\.(\d+)-static\b")
SCAN = ["scripts", "lib", "bin", "test", ".github", ".devcontainer", "Makefile"]

NAME_RE = re.compile(
    r"(?<![A-Za-z0-9_.+-])"
    r"(?:llvm(?:-[a-z0-9]+)*|clang(?:\+\+)?|ld\.lld|lld|llc|opt|FileCheck)"
    r"-(\d{2})(?![0-9])"
    r"|\bllvm\.(\d{2})-static\b")

# (path, refused name) -> reason. Keep short.
HISTORICAL = {
    ("scripts/fixtures/frame-exclusive.elf.hex", f"llvm-mc-{19}"):
        "fixture provenance: the bytes were assembled by LLVM 19",
    ("scripts/fixtures/frame-late.elf.hex", f"llc-{19}"):
        "fixture provenance: the bytes were compiled by LLVM 19",
}


def declared_major(text: str) -> int:
    found = set(DECL_RE.findall(text))
    if len(found) != 1:
        raise SystemExit(f"FAIL llvm-tool-major: {DECLARATION} must pin exactly "
                         f"one llvm.N-static, found {sorted(found)}")
    return int(found.pop())


def problems(path: str, text: str, major: int, historical, used):
    out = []
    names = 0
    for lineno, line in enumerate(text.splitlines(), 1):
        for m in NAME_RE.finditer(line):
            names += 1
            n = int(m.group(1) or m.group(2))
            if n == major:
                continue
            key = (path, m.group(0))
            if key in historical:
                used.add(key)
                continue
            out.append(f"{path}:{lineno}: {m.group(0)} names LLVM {n}, "
                       f"but {DECLARATION} declares {major}")
    return out, names


def tracked() -> list[str]:
    res = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", *SCAN],
                         check=True, capture_output=True)
    return [p for p in res.stdout.decode().split("\0") if p]


def controls(major: int):
    stale = f"llvm-addr2line-{major - 1}"
    used: set = set()
    bad, _ = problems("scripts/planted.sh", f"addr2line={stale} -e x\n", major, {}, used)
    if len(bad) != 1 or not bad[0].startswith("scripts/planted.sh:1:"):
        return f"a stale {stale} was not refused with file:line"
    good, n = problems("scripts/planted.sh",
                       f"llvm-addr2line-{major} -I/usr/lib/llvm-{major}/include\n",
                       major, {}, used)
    if good or n != 2:
        return f"matching -{major} names were refused or not seen"
    hist = {("scripts/fixtures/planted.hex", f"llc-{major - 1}"): "planted"}
    ok, _ = problems("scripts/fixtures/planted.hex", f"# llc-{major - 1} -O2\n",
                     major, hist, used)
    if ok or not used:
        return "a listed historical line was refused"
    return None


def main() -> int:
    major = declared_major((ROOT / DECLARATION).read_text())
    err = controls(major)
    if err:
        print(f"FAIL llvm-tool-major: {err}", file=sys.stderr)
        return 1
    found: list[str] = []
    used: set = set()
    files = names = 0
    for rel in tracked():
        try:
            text = (ROOT / rel).read_text()
        except (UnicodeDecodeError, IsADirectoryError, FileNotFoundError):
            continue
        files += 1
        bad, n = problems(rel, text, major, HISTORICAL, used)
        found += bad
        names += n
    for key in sorted(HISTORICAL.keys() - used):
        found.append(f"{key[0]}: HISTORICAL entry {key[1]!r} matches no line; drop it")
    if found:
        for f in found:
            print(f"FAIL llvm-tool-major: {f}", file=sys.stderr)
        return 1
    report_pass("llvm-tool-major",
                f"{names} versioned LLVM name(s) in {files} tracked file(s) use "
                f"LLVM {major} or are listed history ({len(HISTORICAL)}); planted "
                "stale, matching and historical controls behave",
                files=files, names=names)
    return 0


if __name__ == "__main__":
    sys.exit(main())
