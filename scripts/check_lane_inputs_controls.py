#!/usr/bin/env python3
"""Controls for scripts/lane_inputs.py (GitHub issue #1555, stage 1).

Each control builds a synthetic strace transcript or a scratch repository and
asserts the checker's verdict, so a parser or matcher regression that would
let an undeclared read through goes red here, in seconds, without QEMU:

  - a relative open after chdir resolves where the kernel resolved it;
  - a file the lane wrote before reading it is scratch, not an input;
  - a failed open is not a read;
  - reading an undeclared repository file is a FAIL naming it (the
    completeness control), and declaring it makes the same trace pass;
  - reading a system file that no declared tool owns is a FAIL;
  - a red traced run is refused as a witness;
  - the key changes when a declared input changes (a stale key cannot
    match) and does not change when an undeclared file changes (which is
    exactly why the completeness check above must hold).

Exit code only (0 = pass, 1 = fail).
"""

import contextlib
import copy
import io
import json
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_inputs  # noqa: E402
from pass_line import report_pass  # noqa: E402

FAILURES = []
CHECKED = []


def expect(name, condition):
    CHECKED.append(name)
    if not condition:
        FAILURES.append(name)


INV = {
    "shared": ["Makefile"],
    "shared_tools": ["sh"],
    "shared_env": [],
    "tools": {"sh": {"version": ["true"], "paths": ["/usr/bin/sh"]}},
    "outputs": ["_build/"],
    "ignore": [{"prefix": "/proc/", "reason": "state"}],
    "lanes": {"lane-a": {"inputs": ["scripts/run_a.sh", "kernel/tests/"],
                         "tools": []}},
}

TRACE = """\
100 execve("/usr/bin/sh", ["sh"], 0x0 /* 1 vars */) = 0
100 openat(AT_FDCWD, "Makefile", O_RDONLY) = 3
100 clone(child_stack=NULL, flags=SIGCHLD) = 101
101 chdir("kernel") = 0
101 openat(AT_FDCWD, "tests/fixture.txt", O_RDONLY|O_CLOEXEC) = 4
100 openat(AT_FDCWD, "scripts/run_a.sh", O_RDONLY <unfinished ...>
100 <... openat resumed>) = 5
100 openat(AT_FDCWD, "_build/out.log", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 6
100 openat(AT_FDCWD, "_build/out.log", O_RDONLY) = 6
100 openat(AT_FDCWD, "scripts/missing.sh", O_RDONLY) = -1 ENOENT (No such file or directory)
100 openat(AT_FDCWD, "/proc/self/status", O_RDONLY) = 7
"""


def trace_data(text, status=0, repo="/r"):
    read, written, executed = lane_inputs.parse_trace(text.splitlines(), repo)
    return {"lane": "lane-a", "status": status, "repo": repo,
            "read": sorted(read - written), "written": sorted(written),
            "executed": sorted(executed)}


def main():
    data = trace_data(TRACE)
    expect("chdir-relative open resolves", "/r/kernel/tests/fixture.txt" in data["read"])
    expect("unfinished/resumed open is a read", "/r/scripts/run_a.sh" in data["read"])
    expect("written scratch is not read", "/r/_build/out.log" not in data["read"])
    expect("failed open is not a read", "/r/scripts/missing.sh" not in data["read"])
    undeclared, _ = lane_inputs.classify(INV, "lane-a", data)
    expect("declared trace passes", undeclared == [])

    # The completeness control: the lane reads one file nobody declared.
    extra = TRACE + '100 openat(AT_FDCWD, "scripts/helper.py", O_RDONLY) = 8\n'
    undeclared, _ = lane_inputs.classify(INV, "lane-a", trace_data(extra))
    expect("undeclared repo read is named", undeclared == ["repo scripts/helper.py"])
    fixed = copy.deepcopy(INV)
    fixed["lanes"]["lane-a"]["inputs"].append("scripts/helper.py")
    undeclared, _ = lane_inputs.classify(fixed, "lane-a", trace_data(extra))
    expect("declaring it passes", undeclared == [])

    # A system file outside every declared tool.
    sysread = TRACE + '100 openat(AT_FDCWD, "/opt/x/lib.so", O_RDONLY) = 9\n'
    undeclared, _ = lane_inputs.classify(INV, "lane-a", trace_data(sysread))
    expect("undeclared system read is named", undeclared == ["system /opt/x/lib.so"])

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        trace_file = tmp / "t.json"
        trace_file.write_text(json.dumps(trace_data(TRACE, status=1)))
        orig = lane_inputs.load
        lane_inputs.load = lambda path=None: INV
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                refused = lane_inputs.check("lane-a", trace_file)
            expect("red run refused as witness", refused == 1)
        finally:
            lane_inputs.load = orig

        # Key: declared change moves it, undeclared change does not.
        repo = tmp / "repo"
        (repo / "scripts").mkdir(parents=True)
        (repo / "kernel" / "tests").mkdir(parents=True)
        (repo / "Makefile").write_text("all:\n")
        (repo / "scripts" / "run_a.sh").write_text("echo a\n")
        (repo / "scripts" / "helper.py").write_text("x = 1\n")
        (repo / "kernel" / "tests" / "fixture.txt").write_text("f\n")
        (repo / "scripts" / "lane_inputs.json").write_text(json.dumps(INV))
        run = {"cwd": repo, "check": True, "capture_output": True}
        subprocess.run(["git", "init", "-q"], **run)
        subprocess.run(["git", "add", "-A"], **run)
        before = lane_inputs.key("lane-a", repo)
        expect("key is stable", before == lane_inputs.key("lane-a", repo))
        (repo / "kernel" / "tests" / "fixture.txt").write_text("g\n")
        stale = lane_inputs.key("lane-a", repo)
        expect("declared change moves the key", stale != before)
        (repo / "scripts" / "helper.py").write_text("x = 2\n")
        expect("undeclared change keeps the key", lane_inputs.key("lane-a", repo) == stale)

        # The coarse default inventory: any tracked scripts/ file and any
        # file the build wrote (untracked) move the key.
        coarse = copy.deepcopy(INV)
        coarse["qemu_default"] = {"inputs": ["scripts/"], "artifacts": ["kernel/build/qemu/"],
                                  "tools": []}
        (repo / "kernel" / "build" / "qemu").mkdir(parents=True)
        (repo / "kernel" / "build" / "qemu" / "kernel.elf").write_bytes(b"\x7fELF1")
        (repo / "scripts" / "lane_inputs.json").write_text(json.dumps(coarse))
        base = lane_inputs.key("lane-b", repo)
        expect("default key is stable", base == lane_inputs.key("lane-b", repo))
        (repo / "scripts" / "helper.py").write_text("x = 3\n")
        after_script = lane_inputs.key("lane-b", repo)
        expect("any scripts/ change moves the default key", after_script != base)
        (repo / "kernel" / "build" / "qemu" / "kernel.elf").write_bytes(b"\x7fELF2")
        after_elf = lane_inputs.key("lane-b", repo)
        expect("an ELF change moves the default key", after_elf != after_script)
        (repo / "kernel" / "build" / "qemu" / "extra.img").write_bytes(b"img")
        expect("a new built file moves the default key",
               lane_inputs.key("lane-b", repo) != after_elf)
        # #1555: a measurement the build writes that varies on every
        # rebuild (allocwords) is ignored, and only it; the miss diagnostic
        # names the artifacts component for an ELF change.
        coarse["qemu_default"]["artifact_ignore"] = [{"glob": "*.o.facts/allocwords", "reason": "r"}]
        (repo / "scripts" / "lane_inputs.json").write_text(json.dumps(coarse))
        facts = repo / "kernel" / "build" / "qemu" / "main.o.facts"
        facts.mkdir()
        (facts / "allocwords").write_text("1\n")
        (facts / "deps.d").write_text("a\n")
        ignored = lane_inputs.key_parts("lane-b", repo)
        (facts / "allocwords").write_text("2\n")
        expect("an ignored build measurement keeps the key",
               lane_inputs.key_parts("lane-b", repo) == ignored)
        (facts / "deps.d").write_text("b\n")
        moved = lane_inputs.key_parts("lane-b", repo)
        expect("a sibling build fact still moves the key, as the artifacts component",
               lane_inputs.changed(ignored, moved) == ["artifacts"])
        expect("a lane's own entry wins over the default",
               lane_inputs.entry_of(coarse, "lane-a") is coarse["lanes"]["lane-a"])

    if FAILURES:
        for name in FAILURES:
            print(f"FAIL lane-inputs-controls: {name}", file=sys.stderr)
        return 1
    report_pass("lane-inputs-controls", "trace parsing, completeness and key controls hold", controls=len(CHECKED))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
