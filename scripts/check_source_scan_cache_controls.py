#!/usr/bin/env python3
"""Controls for check_source_scan_cache.py (#808), and for source_scan.per_file,
source_scan.code_only (#815) and source_scan.kernel_tree (#1686)."""

import pathlib
import tempfile

from check_source_scan_cache import REVIEWED, WALKS_BUILD, problems, tracked_modules
from pass_line import CaseCount, report_pass
from source_scan import (FrozenMap, code_only, code_skeleton, compact,
                         kernel_tree, per_file, policy_list, py_code_only,
                         sh_code_only)


def main() -> int:
    cases = CaseCount()
    modules = tracked_modules()
    assert not problems(modules), problems(modules)
    target = "check_stopped_pool_inspection"
    uncached = modules[target].replace("from source_scan import code_only, function_header, kernel_tree, per_file\n",
                                       "from source_scan import code_only, function_header, kernel_tree\n") \
                              .replace("@per_file\n", "")
    assert uncached != modules[target]
    failing = {
        # The #808 shape: a check its controls run in-process, uncached.
        "in-process check without per_file": {target: uncached},
        # The thrashing shape: a bounded functools cache, either spelling.
        "bounded lru_cache": {"check_probe_visit_latch": modules["check_probe_visit_latch"]
                              + "\nfrom functools import lru_cache\n"},
        "functools.lru_cache attribute": {"check_lock_rank_wrappers":
                                          modules["check_lock_rank_wrappers"]
                                          + "\nimport functools\n"
                                          "@functools.lru_cache(maxsize=8)\ndef f(t): return t\n"},
        "functools.cache": {"check_guest_syscalls_dispatched":
                            modules["check_guest_syscalls_dispatched"]
                            + "\nfrom functools import cache\n"},
        # A new in-process control of an unlisted uncached check.
        "new in-process controls": {"check_zz_controls": "import check_zz\n",
                                    "check_zz": "import pathlib\n"},
        # GitHub issue #815: code_only caches nothing; importing it alone
        # is not per_file use.
        "imports only code_only": {"check_zz_controls": "import check_zz\n",
                                   "check_zz": "from source_scan import code_only\n"},
    }
    for name, change in failing.items():
        cases.note()
        assert problems({**modules, **change}), name
    # GitHub issue #1686: a checker walking kernel/ itself, in any spelling,
    # and a stale or misplaced WALKS_BUILD entry.
    for name, change in {
        "KERNEL.rglob": {"check_irq_eoi": modules["check_irq_eoi"]
                         + "\nx = sorted(KERNEL.rglob('*.tkb'))\n"},
        "Path('kernel').rglob": {"check_zz": "from pathlib import Path\n"
                                 "x = Path('kernel').rglob('*.S')\n"},
        "root / 'kernel' rglob": {"check_zz": "def f(root):\n"
                                  "    return (root / 'kernel').rglob('*')\n"},
    }.items():
        cases.note()
        assert problems({**modules, **change}), name
    cases.note()
    assert problems(modules, walks_build={**WALKS_BUILD, "check_irq_eoi": "x"}), \
        "stale: no kernel rglob"
    cases.note()
    assert problems(modules, walks_build={**WALKS_BUILD, "check_nothing": "x"}), \
        "stale: not a script"
    cases.note()
    assert not problems({**modules, "check_zz": "import pathlib\n"
                         "x = pathlib.Path('linux_user').rglob('*.tkb')\n"}), "non-kernel rglob"
    # kernel_tree itself: a file planted under kernel/build (the #1628
    # mutant) is never yielded; sources beside it are, sorted.
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        for relative in ("kernel/b.tkb", "kernel/a/c.tkb", "kernel/a/d.S",
                         "kernel/build/riscv32_bare/mutant/planted.tkb",
                         "kernel/build/qemu/main.o.facts/frame-offsets.inc"):
            (root / relative).parent.mkdir(parents=True, exist_ok=True)
            (root / relative).write_text("")
        cases.note()
        assert kernel_tree(root) == [root / "kernel/a/c.tkb", root / "kernel/b.tkb"]
        cases.note()
        assert kernel_tree(root, "*.inc") == []
        cases.note()
        assert all("build" not in p.parts for p in kernel_tree(root, "*"))
    # policy_list (#1660): a module-name entry is its root and listed
    # members, a member joined through the root is covered, a non-member is
    # not, and an unknown module is refused.
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "kernel/m/sub").mkdir(parents=True)
        (root / "kernel/m/root.tkb").write_text(
            '// module x { "decoy.tkb" }\nmodule m {\n    "a.tkb",\n    "sub/b.tkb",\n    "../c.tkb"\n}\n')
        (root / "kernel/LIST").write_text("# header\nkernel/other.tkb\nm\n")
        cases.note()
        assert policy_list(root / "kernel/LIST", root) == [
            "kernel/other.tkb", "kernel/m/root.tkb", "kernel/m/a.tkb",
            "kernel/m/sub/b.tkb", "kernel/c.tkb"]
        cases.note()
        assert "kernel/m/d.tkb" not in policy_list(root / "kernel/LIST", root)
        (root / "kernel/LIST").write_text("x\n")
        cases.note()
        try:
            policy_list(root / "kernel/LIST", root)
            raise AssertionError("a commented-out module root was read")
        except ValueError:
            pass
    cases.note()
    assert problems(modules, {**REVIEWED, "check_nothing": "x"}), "stale unimported"
    cases.note()
    assert problems(modules, {**REVIEWED, target: "x"}), "stale: uses helper"
    cases.note()
    # Transitive use counts: a check importing a module that uses per_file.
    assert not problems({**modules, "check_zz_controls": "import check_zz\n",
                         "check_zz": "import check_probe_visit_latch\n"}), "transitive"

    # per_file: unbounded, and a mutable result is refused.
    calls = []

    @per_file
    def scan(text):
        calls.append(text)
        return tuple(text)
    for text in [str(i) for i in range(100)] * 2:
        scan(text)
    cases.note()
    assert len(calls) == 100, "per_file evicted an entry"

    @per_file
    def mutable(text):
        return [text]
    cases.note()
    try:
        mutable("x")
        raise AssertionError("per_file accepted a list result")
    except TypeError:
        pass
    frozen = per_file(lambda text: FrozenMap({text: 1}))("y")
    cases.note()
    try:
        frozen["z"] = 2
        raise AssertionError("FrozenMap accepted a write")
    except TypeError:
        pass
    # code_only (#815): comments blanked in place, literals kept.
    for source, want in [
        ("a(); // b()\n", "a();       \n"),
        ("a(); /* b()\nc() */ d();", "a();       \n       d();"),
        ('s("http://x"); // y', 's("http://x");     '),
        ("x = '\"'; // \"y", "x = '\"';      "),
        ('t("/* not */"); u();', 't("/* not */"); u();'),
    ]:
        cases.note()
        got = code_only(source)
        assert got == want and len(got) == len(source), (source, got)
    # GitHub issue #818: the other comment rules, each length-preserving
    # but compact, whose output is a hash input.
    for function, source, want in [
        (code_skeleton, 'f("{") /* } */ g(\'(\');', 'f(   )         g(   );'),
        (code_skeleton, "a(); // {\nb();", "a();     \nb();"),
        (py_code_only, 'x = "#k"  # c\ny = 1\n', 'x = "#k"     \ny = 1\n'),
        (sh_code_only, 'a "#q" $# ${#v} # c\n', 'a "#q" $# ${#v}    \n'),
        (sh_code_only, "f() {  # args\n  it's\n}\n", None),
        (sh_code_only, "cat <<'EOF'\n# kept\ndon't\nEOF\nx # c\n",
         "cat <<'EOF'\n# kept\ndon't\nEOF\nx    \n"),
    ]:
        cases.note()
        got = function(source)
        assert len(got) == len(source), (function.__name__, source, got)
        if want is not None:
            assert got == want, (function.__name__, source, got)
    cases.note()
    assert compact('a ( 1 ) ; // c\n s( " x  y " ) /* d */') == 'a(1);s(" x  y ")'
    report_pass("source-scan-cache controls",
                f"production passes and {cases.ran} uncached, bounded, stale, kernel-walk or "
                f"mutable shapes and comment blankings behave as specified", controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
