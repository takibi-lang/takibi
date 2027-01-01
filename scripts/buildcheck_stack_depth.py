#!/usr/bin/env python3
"""Refuse a kernel image whose deepest static call path grew (GitHub issue #1571).

buildcheck_frame_size.py bounds single frames. It cannot see a path: on
2026-12-09 inlining moved bytes from callees into callers without making
any path deeper, while large arrays and by-value records made real paths
deeper with no single frame over the ceiling. Every arm64 kernel stack is
16 KiB; the AMD64 image has a 128 KiB boot stack and 16 KiB stacks for NMI
and double fault (#2786). Frames are buildcheck_frame_size.py's, the return
address included.

For one Takibi kernel object, sum LLVM's .stack_sizes frames along the
direct-call edges between the compiled symbols (OBJECT.facts/symbols.tsv)
and take the deepest path. Each instance of a generic function is a symbol
of its own there (#2446). A function counts 0, and is walked through, only
when the object has no symbol of its name, so no call to it is left in the
object: every call was inlined. A symbol that the object calls and does not
define, and a function of the object that the compiler's table does not
name, are errors. Not measured, and so not bounded here:
indirect calls (function values, exception vectors), module assembly and
the separately assembled objects, and recursion (a back edge to a function
already on the path is cut). The number is a lower bound on real depth,
used as a ratchet.

Usage: buildcheck_stack_depth.py OBJECT...
"""
import sys
from pathlib import Path

from buildcheck_frame_size import frames, undefined_symbols
from call_graph_table import read_symbols
from pass_line import report_pass

# Deepest static path measured 2026-12-09 (#1571), re-measured 2026-12-10
# after #1594 moved the cow-read probe's render buffer off the exec path,
# and again after #1650 took the httpd image check and the pair map's
# finish off the frames live under the exec chain, and after #1651 lent the
# ELF load plans to the pair/segment mappers by `borrow &` instead of copying,
# and after #1651 stage 2 lent the resolved exec images to reserve/commit,
# plus a margin, keyed by the object's build-directory path: (depth, margin).
# Re-measured 2026-12-25 (#2561) after the used ring's copy, the
# dispatcher's arms and the landing's root read got smaller, and again with
# the frames of generic instances (#2446) and with one slot for locals of
# disjoint blocks (#2567). The debug images have the larger margin, since a
# named local costs them storage: two branches that each fit used up 256
# together. Lower a budget when its path
# shrinks: one more than twice its margin above the measured depth is refused
# as stale. Every pass prints what is left.
# The AMD64 boot image: measured 2026-12-28 (#2786), amd64_boot_main down to
# the page table code. It has one CPU and one image, not yet a debug one.
# The maintainer decided the row, 288 B plus the 256 B margin, on 2026-12-28,
# and 3216 B plus the margin the same day: the boot memory map and hardware
# facts are locals of amd64_boot_main until they move to static storage.
MARGIN = 256
DEBUG_MARGIN = 512
BUDGET = {
    "qemu/main.o": (7008, MARGIN),
    "qemu/main.debug.o": (8704, DEBUG_MARGIN),
    "rpi5/main.o": (6912, MARGIN),
    "rpi5/main.debug.o": (8720, DEBUG_MARGIN),
    "amd64/main.o": (3216, MARGIN),
}


def mismatches(key, table, measured, undefined):
    """Symbols whose frame the two tables together do not give (#2446)."""
    return [f"{key}: the object defines {name}, which symbols.tsv does not name"
            for name in sorted(measured.keys() - table.keys())] + [
            f"{key}: the object calls {name} ({table[name][0]}) and has no frame for it"
            for name in sorted((table.keys() - measured.keys()) & undefined)]


def deepest(measured, graph):
    """(depth, path) of the deepest direct-call path; back edges are cut."""
    memo = {}
    on_path = set()

    def walk(name):
        if name in memo:
            return memo[name]
        on_path.add(name)
        best = (0, ())
        for callee in sorted(graph.get(name, ())):
            if callee not in on_path:
                found = walk(callee)
                if found[0] > best[0]:
                    best = found
        on_path.discard(name)
        memo[name] = (measured.get(name, 0) + best[0], (name,) + best[1])
        return memo[name]

    sys.setrecursionlimit(max(10000, 4 * len(graph) + 1000))
    best = (0, ())
    for name in sorted(set(graph) | set(measured)):
        found = walk(name)
        if found[0] > best[0]:
            best = found
    return best


def image_key(path):
    parts = Path(path).parts
    return "/".join(parts[-2:])


def problems(key, depth, path, measured, budget=BUDGET):
    if key not in budget:
        return [f"{key}: no depth budget for this image"]
    accepted, margin = budget[key]
    limit = accepted + margin
    # Every frame with its size: the largest ones are what to look at (#2561).
    route = " > ".join(f"{name} {measured.get(name, 0)}" for name in path)
    if depth > limit:
        return [f"{key}: deepest static call path {depth} B exceeds its budget "
                f"{limit} B ({route}); shrink the path rather than raising the number"]
    if limit - depth > 2 * margin:
        return [f"{key}: deepest static call path {depth} B is far under its budget "
                f"{limit} B; lower the budget to {depth} + {margin}"]
    return []


def main(argv):
    if not argv:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    failures = []
    summary = []
    for name in argv:
        data = Path(name).read_bytes()
        measured = frames(data)
        table = read_symbols(name + ".facts/symbols.tsv")
        depth, path = deepest(measured, {symbol: calls for symbol, (_, calls) in table.items()})
        key = image_key(name)
        found = mismatches(key, table, measured, undefined_symbols(data))
        found += problems(key, depth, path, measured)
        failures += found
        if not found:
            summary.append(f"{key} {depth} B, {sum(BUDGET[key]) - depth} B left")
    for failure in failures:
        print(f"FAIL stack-depth: {failure}")
    if failures:
        return 1
    report_pass("stack-depth", "; ".join(summary) + " within budget (direct calls only; "
                "indirect calls, assembly and recursion not measured)",
                images=len(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
