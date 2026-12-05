#!/usr/bin/env python3
"""Compare linked kernel space against a base commit (GitHub issues #716/#717).

A space checkpoint needs a before/after measurement of both production
kernels. Doing it by hand meant a worktree, two builds, llvm-size, an
llvm-nm symbol diff and the image end, each typed again for every change.
This does exactly that and prints the table the evidence documents use:

    python3 scripts/space_delta.py [BASE]      # BASE defaults to origin/main

The working tree's kernels are built with `make kernelbuild-qemu
kernelbuild-rpi5`; the base is built in a temporary worktree, removed
afterwards. Separate symbol lists attribute size changes in data/BSS and
read-only data. Read-only attribution uses sized r/R symbols from llvm-nm
and skips ambiguous names. Aliases with different names can describe the
same bytes, so symbol changes are not additive. usable_ram_start says whether
the image span and its page reservations moved. The report ends with the
kernel memory map check and
its status, so a moved layout is seen here and not first in a land; refresh
with `scripts/buildcheck_kernel_memory_map.py --update`.
"""

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS = {"qemu": "kernel/build/qemu/kernel.elf",
           "rpi5": "kernel/build/rpi5/kernel.elf"}


def sh(args, cwd):
    subprocess.run(args, cwd=cwd, check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.STDOUT, timeout=3600)


def build(tree):
    sh(["make", "kernelbuild-qemu", "kernelbuild-rpi5"], tree)


def sizes(elf):
    out = subprocess.run(["llvm-size-19", str(elf)], text=True, check=True,
                         stdout=subprocess.PIPE).stdout.splitlines()[1].split()
    return {"text": int(out[0]), "data": int(out[1]), "bss": int(out[2])}


def symbol_sizes(nm_output):
    writable = {}
    readonly = {}
    ambiguous = set()
    for line in nm_output.splitlines():
        parts = line.split()
        if len(parts) != 4:
            continue
        _, size, kind, name = parts
        if kind in "bBdD":
            writable[name] = int(size, 16)
        elif kind in "rR" and int(size, 16):
            if name in readonly:
                ambiguous.add(name)
            readonly[name] = int(size, 16)
    return writable, readonly, ambiguous


def symbol_deltas(target, before, after, *, ambiguous=()):
    return [f"{target}: {name} {before.get(name)} -> {after.get(name)}"
            for name in sorted(set(before) | set(after))
            if not name.startswith("@") and name not in ambiguous
            and before.get(name) != after.get(name)]


def symbols(elf):
    out = subprocess.run(["llvm-nm-19", "-S", str(elf)], text=True, check=True,
                         stdout=subprocess.PIPE).stdout
    table, readonly, ambiguous = symbol_sizes(out)
    out = subprocess.run(["llvm-nm-19", str(elf)], text=True, check=True,
                         stdout=subprocess.PIPE).stdout
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[2] == "usable_ram_start":
            table["@usable_ram_start"] = int(parts[0], 16)
    return table, readonly, ambiguous


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base", nargs="?", default="origin/main",
                        help="base commit to compare against (default: %(default)s)")
    return parser.parse_args(argv)


def main():
    base = parse_args(sys.argv[1:]).base
    build(ROOT)
    with tempfile.TemporaryDirectory(prefix="takibi-space-base-") as tmp:
        tree = Path(tmp) / "base"
        sh(["git", "worktree", "add", "-q", "--detach", str(tree), base], ROOT)
        try:
            build(tree)
            print(f"base {base} -> working tree")
            print("| | " + " | ".join(f"{t} base | {t} change" for t in TARGETS) + " |")
            rows = {}
            diffs = []
            readonly_diffs = []
            for target, rel in TARGETS.items():
                before, after = tree / rel, ROOT / rel
                sb, sa = sizes(before), sizes(after)
                yb, rb, ambiguous_before = symbols(before)
                ya, ra, ambiguous_after = symbols(after)
                for key in ("text", "data", "bss"):
                    rows.setdefault(key, []).extend([sb[key], sa[key]])
                rows.setdefault("usable_ram_start", []).extend(
                    [hex(yb.get("@usable_ram_start", 0)),
                     hex(ya.get("@usable_ram_start", 0))])
                diffs.extend(symbol_deltas(target, yb, ya))
                readonly_diffs.extend(symbol_deltas(
                    target, rb, ra, ambiguous=ambiguous_before | ambiguous_after))
            for key, values in rows.items():
                print(f"| {key} | " + " | ".join(str(v) for v in values) + " |")
            print("data/BSS symbols changed:" if diffs else "no data/BSS symbol changed size")
            for line in diffs:
                print("  " + line)
            print("Read-only data symbols changed:" if readonly_diffs
                  else "no read-only data symbol changed size")
            for line in readonly_diffs:
                print("  " + line)
        finally:
            sh(["git", "worktree", "remove", "--force", str(tree)], ROOT)
    # A moved usable_ram_start moves the allocator capacities the memory map
    # records, and only the land's kernelbuild would otherwise say so (#1013:
    # a +32 KiB move measured here went red in the land). The kernels above
    # are the ones the check reads.
    return subprocess.run([sys.executable,
                           "scripts/buildcheck_kernel_memory_map.py"],
                          cwd=ROOT, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
