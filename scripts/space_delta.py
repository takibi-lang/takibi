#!/usr/bin/env python3
"""Compare linked kernel space against a base commit (GitHub issues #716/#717).

A space checkpoint needs a before/after measurement of both production
kernels. Doing it by hand meant a worktree, two builds, llvm-size, an
llvm-nm symbol diff and the image end, each typed again for every change.
This does exactly that and prints the table the evidence documents use:

    python3 scripts/space_delta.py [BASE]      # BASE defaults to origin/main

The working tree's kernels are built with `make kernelbuild-qemu
kernelbuild-rpi5 kernelbuild-production`; the base is built in a temporary
worktree under this worktree's git directory, removed afterwards. Separate symbol lists attribute size changes in data/BSS and
read-only data. Read-only attribution uses sized r/R symbols from llvm-nm
and skips ambiguous names. Aliases with different names can describe the
same bytes, so symbol changes are not additive. usable_ram_start says whether
the image span and its page reservations moved. The report ends with the
kernel memory map check and
its status, so a moved layout is seen here and not first in a land; refresh
with `scripts/buildcheck_kernel_memory_map.py --update`.

The table above measures kernel.elf, the image the test root links (the
self-test driver and every #[test_only] function). A second table measures
kernel-production.elf, the production root's image, and says whether its
loaded bytes (llvm-objcopy -O binary) are identical to the base's: a source
move can keep every size and still reorder the GOT (GitHub issue #1694).
"""

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS = {"qemu": "kernel/build/qemu/kernel.elf",
           "rpi5": "kernel/build/rpi5/kernel.elf"}
PRODUCTION_TARGETS = {"qemu": "kernel/build/qemu/kernel-production.elf",
                      "rpi5": "kernel/build/rpi5/kernel-production.elf"}


def sh(args, cwd):
    subprocess.run(args, cwd=cwd, check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.STDOUT, timeout=3600)


# Only locked wrapper targets (`<name>: build` whose recipe runs
# $(KERNEL_BUILD_LOCK_RUN)). A file target named here is built by this
# top-level make outside kernel/build's lock, at the same time as a locked
# sub-make writes the same objects: under -j an EL0 probe's .o was linked
# while the other process had just truncated it (GitHub issue #1872).
BUILD_TARGETS = ("kernelbuild-qemu", "kernelbuild-rpi5", "kernelbuild-production")


def build(tree, log, argv=None):
    """Build the targets in `tree`, writing make's output to `log`.

    On failure stop with the log's path: the base tree is removed on the way
    out, so the log lives in the git directory, not in it (GitHub issue
    #1874: the output used to go to DEVNULL and the error named no cause).
    """
    log = Path(log)
    log.parent.mkdir(parents=True, exist_ok=True)
    with open(log, "wb") as out:
        result = subprocess.run(argv or ["make", *BUILD_TARGETS], cwd=tree,
                                stdout=out, stderr=subprocess.STDOUT,
                                timeout=3600, check=False)
    if result.returncode != 0:
        raise SystemExit(f"space_delta: build in {tree} failed "
                         f"(exit {result.returncode}); log: {log}")


def scratch_parent():
    """Where the base worktree goes: this worktree's own git directory.

    Not $TMPDIR or /tmp: a sandbox may refuse builds there (GitHub issue
    #1872), and `git worktree add` already writes to the git directory.
    """
    out = subprocess.run(["git", "rev-parse", "--absolute-git-dir"], cwd=ROOT,
                         check=True, capture_output=True, text=True)
    return Path(out.stdout.strip())


def image_bytes(elf, scratch, tag):
    out = Path(scratch) / f"{tag}-{Path(elf).parent.name}.bin"
    subprocess.run(["llvm-objcopy-20", "-O", "binary", str(elf), str(out)],
                   check=True)
    return out.read_bytes()


def image_verdict(before, after):
    """How two loaded images compare: identical, or where they first differ."""
    if before == after:
        return "identical"
    first = next((i for i, (a, b) in enumerate(zip(before, after)) if a != b),
                 min(len(before), len(after)))
    changed = sum(a != b for a, b in zip(before, after))
    return (f"differ ({len(before)} -> {len(after)} bytes, {changed} changed "
            f"in the common span, first at offset {first:#x})")


def sizes(elf):
    out = subprocess.run(["llvm-size-20", str(elf)], text=True, check=True,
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
    out = subprocess.run(["llvm-nm-20", "-S", str(elf)], text=True, check=True,
                         stdout=subprocess.PIPE).stdout
    table, readonly, ambiguous = symbol_sizes(out)
    out = subprocess.run(["llvm-nm-20", str(elf)], text=True, check=True,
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
    logs = scratch_parent() / "space-delta"
    build(ROOT, logs / "change.log")
    with tempfile.TemporaryDirectory(prefix="takibi-space-base-",
                                     dir=scratch_parent()) as tmp:
        tree = Path(tmp) / "base"
        sh(["git", "worktree", "add", "-q", "--detach", str(tree), base], ROOT)
        try:
            build(tree, logs / "base.log")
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
            print("production images (kernel-production.elf):")
            print("| | " + " | ".join(f"{t} base | {t} change"
                                      for t in PRODUCTION_TARGETS) + " |")
            rows = {}
            verdicts = []
            for target, rel in PRODUCTION_TARGETS.items():
                before, after = tree / rel, ROOT / rel
                sb, sa = sizes(before), sizes(after)
                for key in ("text", "data", "bss"):
                    rows.setdefault(key, []).extend([sb[key], sa[key]])
                verdicts.append(f"{target} production image bytes: " + image_verdict(
                    image_bytes(before, tmp, "base"), image_bytes(after, tmp, "change")))
            for key, values in rows.items():
                print(f"| {key} | " + " | ".join(str(v) for v in values) + " |")
            for line in verdicts:
                print(line)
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
