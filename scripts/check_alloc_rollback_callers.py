#!/usr/bin/env python3
"""The alloc-rollback caller-frame assertion still names the real chain.

Each EXPECTED_CALLERS chain must exist in the kernel (every function
defined, each called from the next), kernel_alloc_rollback.gdb must assert
it before forcing that point, and the comparison must refuse the swapped
caller that reached the #1348 red land.
"""

import re
import sys
from pathlib import Path

from alloc_rollback_callers import EXPECTED_CALLERS, caller_mismatch
from pass_line import report_pass
from source_scan import code_only, function_header, kernel_tree


def function_bodies(sources):
    bodies = {}
    for text in sources:
        text = code_only(text)
        starts = [(m.start(), m.group(1)) for m in
                  function_header(suffix=r"\(").finditer(text)]
        for index, (start, name) in enumerate(starts):
            end = starts[index + 1][0] if index + 1 < len(starts) else len(text)
            bodies[name] = text[start:end]
    return bodies


def inline_names(sources):
    """Functions declared inline: the debug info records no inlined frame, so
    a chain names the function they are inlined into."""
    return {name for text in sources
            for name in re.findall(r"\binline\s+fn\s+(\w+)\s*\(", code_only(text))}


def calls(bodies, inline, caller, callee):
    """CALLER calls CALLEE, itself or through one inline function."""
    called = re.compile(rf"\b{callee}\(")
    if called.search(bodies[caller]):
        return True
    return any(re.search(rf"\b{name}\(", bodies[caller])
               and called.search(bodies[name])
               for name in inline if name != caller and name in bodies)


def problems(bodies, inline, gdb_text):
    found = []
    for point, chain in EXPECTED_CALLERS.items():
        for name in chain:
            if name not in bodies:
                found.append(f"point {point}: {name} is not a kernel function")
        for callee, caller in zip(chain, chain[1:]):
            if caller in bodies and \
                    not calls(bodies, inline, caller, callee):
                found.append(f"point {point}: {caller} no longer calls {callee}")
        block = gdb_text.split(f"$alloc_rollback_point == {point}\n", 1)
        before_force = block[1].split("takibi-force-variant-return", 1)[0] \
            if len(block) == 2 else ""
        if f"alloc-rollback-expect-callers {point}" not in before_force:
            found.append(f"point {point}: kernel_alloc_rollback.gdb does not "
                         "assert its callers before forcing")
    return found


def main():
    sources = [p.read_text() for p in kernel_tree(".", "*.tkb")]
    bodies = function_bodies(sources)
    gdb_text = Path("scripts/kernel_alloc_rollback.gdb").read_text()
    inline = inline_names(sources)
    found = problems(bodies, inline, gdb_text)
    chain = EXPECTED_CALLERS[6]
    controls = 0
    # The live comparison: the right chain passes, the red land's refused.
    assert caller_mismatch(list(chain) + ["outer"], chain) is None
    assert caller_mismatch(["address_space_ensure_root",
                            "address_space_probe_root_acquire"], chain)
    controls += 1
    # A kernel whose caller was swapped back to the old function.
    swapped = dict(bodies)
    for name in (chain[1], *inline):
        if name in swapped:
            swapped[name] = swapped[name].replace(
                chain[0] + "(", "address_space_ensure_root(")
    assert problems(swapped, inline, gdb_text), "a swapped caller passed"
    controls += 1
    # An intermediate caller with a frame of its own is not the chain.
    planted = dict(bodies)
    planted[chain[1]] = f"fn {chain[1]}() {{ planted_frame(); }}"
    planted["planted_frame"] = f"fn planted_frame() {{ {chain[0]}(); }}"
    assert problems(planted, inline, gdb_text), "a framed intermediate passed"
    controls += 1
    # A GDB script that forces without asserting.
    assert problems(bodies, inline, gdb_text.replace(
        "alloc-rollback-expect-callers", "echo")), "a missing assertion passed"
    controls += 1
    if found:
        for line in found:
            print(f"FAIL alloc-rollback-callers: {line}", file=sys.stderr)
        sys.exit(1)
    report_pass("alloc-rollback-callers",
                "each forced point's caller chain exists in the kernel and is "
                "asserted before forcing; swapped-caller controls refused",
                points=len(EXPECTED_CALLERS), controls=controls)


if __name__ == "__main__":
    main()
