#!/usr/bin/env python3
"""Controls for buildcheck_stack_depth.py (GitHub issue #1571)."""
from buildcheck_frame_size import SYMBOL, frames, undefined_symbols
from buildcheck_stack_depth import (BUDGET, MARGIN, deepest, mismatches,
                                    problems)
from call_graph_table import TableError, parse_symbols
from check_frame_size_controls import fixture, replaced, section_location
from pass_line import CaseCount, report_pass

CASES = CaseCount()


def table(rows):
    return parse_symbols("symbol\tdefinition\tcallees\n" + "".join(
        f"{name}\t{name.split('$')[0]}@a.tkb:1\t{','.join(calls) or '-'}\n"
        for name, calls in rows))


def calls_of(symbols):
    return {symbol: calls for symbol, (_, calls) in symbols.items()}


def main():
    budget = {"img": (1000 - MARGIN, MARGIN)}
    # main > a (inlined away, no frame) > b; main > c; b > main is recursion.
    graph = calls_of(table([("main", ["a", "c"]), ("a", ["b"]), ("b", ["main"]), ("c", [])]))
    sizes = dict(main=100, b=600, c=50)
    CASES.note()
    depth, path = deepest(sizes, graph)
    # Entering the cycle at a: a > b > main > c, the back edge main > a cut.
    assert (depth, path) == (750, ("a", "b", "main", "c")), (depth, path)
    CASES.note()
    assert not problems("img", 900, path, sizes, budget)
    # Planted: a 400-byte array on b's frame makes the path deeper than budget.
    CASES.note()
    deeper = deepest(dict(sizes, b=1000), graph)
    found = problems("img", deeper[0], deeper[1], dict(sizes, b=1000), budget)
    assert found and "exceeds its budget" in found[0], found
    # The refusal names each frame of the path with its size (#2561).
    assert "a 0 > b 1000 > main 100 > c 50" in found[0], found
    CASES.note()
    found = problems("img", 1000 - 2 * MARGIN - 1, path, sizes, budget)
    assert found and "far under" in found[0], found
    CASES.note()
    found = problems("other", 10, path, sizes, budget)
    assert found and "no depth budget" in found[0], found

    # Two instances of one generic function (#2446): each has its own frame,
    # and the path goes through the one that is called.
    generic = table([("main", ["copy$u8"]), ("other", ["copy$usize"]),
                     ("copy$u8", ["leaf"]), ("copy$usize", ["leaf"]), ("leaf", [])])
    sizes = {"main": 100, "other": 10, "copy$u8": 1568, "copy$usize": 16, "leaf": 32}
    CASES.note()
    assert deepest(sizes, calls_of(generic)) == (1700, ("main", "copy$u8", "leaf"))
    CASES.note()
    assert mismatches("img", generic, sizes, set()) == []
    # A symbol of the object without a line is refused, not counted 0.
    CASES.note()
    found = mismatches("img", generic, dict(sizes, **{"copy$u16": 48}), set())
    assert len(found) == 1 and "defines copy$u16, which" in found[0], found
    # Without a frame, a function is inlined only if nothing calls its symbol.
    CASES.note()
    inlined = {name: size for name, size in sizes.items() if name != "copy$u8"}
    assert mismatches("img", generic, inlined, {"outside"}) == []
    CASES.note()
    found = mismatches("img", generic, inlined, {"copy$u8", "outside"})
    assert len(found) == 1 and "calls copy$u8 (copy@a.tkb:1) and has no frame" in found[0], found
    # The undefined names come from the object: take one function's definition away.
    CASES.note()
    obj = fixture("exclusive")
    _, symtab = section_location(obj, ".symtab")
    _, strtab = section_location(obj, ".strtab")
    victim = sorted(frames(obj))[0]
    offset = obj.index(victim.encode() + b"\0", strtab.offset) - strtab.offset
    at = next(at for at in range(symtab.offset, symtab.offset + symtab.size, SYMBOL.size)
              if SYMBOL.unpack_from(obj, at)[0] == offset)
    assert victim not in undefined_symbols(obj)
    assert victim in undefined_symbols(replaced(obj, "<H", at + 6, 0))
    # The AMD64 boot image (#2786): frames of Takibi's own x86-64 object,
    # each with its return address. meta_chain > meta_middle > meta_large.
    measured = frames(fixture("amd64"))
    amd64 = calls_of(table([("meta_chain", ["meta_middle", "meta_small"]),
                            ("meta_middle", ["meta_large"]), ("meta_large", []),
                            ("meta_small", []), ("meta_leaf", [])]))
    CASES.note()
    depth, path = deepest(measured, amd64)
    assert (depth, path) == (2240, ("meta_chain", "meta_middle", "meta_large")), (depth, path)
    # The row itself: its limit passes, one byte more is refused. The depths
    # come from the row, so a changed row keeps both cases meaning the same.
    CASES.note()
    limit = sum(BUDGET["amd64/main.o"])
    assert not problems("amd64/main.o", limit, path, measured)
    CASES.note()
    found = problems("amd64/main.o", limit + 1, path, measured)
    assert found and "exceeds its budget" in found[0], found
    CASES.note()
    try:
        parse_symbols("symbol\tdefinition\tcallees\nmain\ta@a.tkb:1\t-\nmain\tb@a.tkb:2\t-\n")
    except TableError as error:
        assert "repeated symbol" in str(error), error
    else:
        raise AssertionError("a symbol with two lines was accepted")
    report_pass("stack-depth controls",
                "an inlined-away hop is walked, recursion is cut, a planted "
                "deeper frame (named with its size) and a stale or missing budget are refused; "
                "each generic instance has its own frame, and a symbol without a line, or "
                "called without a frame, is refused; an AMD64 path over the image's row is refused",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
