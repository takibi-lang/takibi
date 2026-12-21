#!/usr/bin/env python3
"""Print the first source in a kernel ELF's use closure that is newer than it.

GitHub issue #1949. The stale-kernel guard (scripts/kernel_elf_freshness.sh)
used to search whole directory trees and prune the ones it believed belonged
to another arch or platform (#1841, #1827, D2838). A tree is not a use
closure: a riscv-only file blocked arm64 lanes, and the QEMU kernel really
does import kernel/platform/rpi5 files that the platform pruning hid.

The closure comes from the build itself:
  * every link or assemble rule writes `<target>.inputs`, its `$^`, one path
    per line (Makefile's `record_inputs`);
  * every Takibi object has the compiler's own `<object>.facts/deps.d`.

From the ELF, a node with a deps.d contributes the deps.d's sources; a node
with an `.inputs` contributes its inputs, recursively. Every node reached is
compared against the ELF, so a rebuilt-but-not-relinked object counts too.

Usage: kernel_elf_sources.py [--complete] <repo-root> <elf>
Prints the newer path (relative to the repo root when inside it) and exits 0;
prints nothing and exits 0 when the ELF is fresh; exits 2 when the ELF has no
`.inputs` (built before #1949, or by a rule that does not record it); prints
a reached object or ELF with neither `.inputs` nor deps.d and exits 3.

--complete (#1963, scripts/buildcheck_kernel_elf_closure.py) ignores
timestamps and walks the whole closure: exit 0 when every reached object and
ELF has a record, otherwise the exit codes above.
"""

import os
import sys


def deps_d_sources(path):
    with open(path, encoding="utf-8") as handle:
        text = handle.read().replace("\\\n", " ")
    return [tok for tok in text.split() if not tok.endswith(":")]


def inputs_of(path):
    with open(path, encoding="utf-8") as handle:
        return [line.strip() for line in handle if line.strip()]


def main(argv):
    complete = len(argv) > 1 and argv[1] == "--complete"
    if complete:
        argv = argv[:1] + argv[2:]
    root, elf = argv[1], argv[2]
    inputs = elf + ".inputs"
    if not os.path.isfile(inputs):
        return 2
    elf_mtime = os.stat(elf).st_mtime_ns

    def resolve(path):
        return path if os.path.isabs(path) else os.path.join(root, path)

    seen = set()
    stack = [resolve(p) for p in inputs_of(inputs)]
    while stack:
        node = stack.pop()
        if node in seen:
            continue
        seen.add(node)
        deps = node + ".facts/deps.d"
        recorded = node + ".inputs"
        try:
            mtime = os.stat(node).st_mtime_ns
        except FileNotFoundError:
            # make deletes intermediate objects after linking; one whose
            # records remain is judged through them. Without records it is
            # a prerequisite make would have to build: not fresh.
            known = os.path.isfile(deps) or os.path.isfile(recorded)
            if complete and not known and node.endswith((".o", ".elf")):
                print(os.path.relpath(node, root) if node.startswith(root + os.sep) else node)
                return 3
            mtime = 0 if known else elf_mtime + 1
        if mtime > elf_mtime and not complete:
            print(os.path.relpath(node, root) if node.startswith(root + os.sep) else node)
            return 0
        if os.path.isfile(deps):
            stack.extend(resolve(p) for p in deps_d_sources(deps))
        if os.path.isfile(recorded):
            stack.extend(resolve(p) for p in inputs_of(recorded))
        elif node.endswith((".o", ".elf")) and not os.path.isfile(deps):
            # A built object or image whose own inputs are unknown: fail
            # closed rather than treat it as a leaf (#1949).
            print(os.path.relpath(node, root) if node.startswith(root + os.sep) else node)
            return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
