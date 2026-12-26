#!/usr/bin/env python3
"""A linux_user program is built again when a file it uses changes (#2508).

The Makefile takes the prerequisites of these objects from the deps.d file
that the compiler writes beside each of them. Before that they were lists
written by hand, and 45 of 131 programs missed a file that they use, so a
change of that file left an old program that still passed.

  - Each object has its deps.d, and the file names that object: make ignores
    one that names another target in silence.
  - Two files are declared changed with `make -n -W`, which runs and touches
    nothing. The objects that make would compile are exactly those whose
    deps.d names one of the files.
  - The same without the deps.d files must miss programs. If it does not, the
    lists by hand are back, or the question proves nothing.

  usage: buildcheck_linux_user_deps.py OBJECT ...   (run by _linuxbuild)
"""

import os
import pathlib
import subprocess
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
# locked_cell.tkb is the file that six programs did not name (D3771).
# slot_pool_wait.tkb is used by ext2_host, which has a rule of its own.
CHANGED = ("kernel/lib/locked_cell.tkb", "kernel/lib/slot_pool_wait.tkb")


def again(name):
    # The object alone is not enough: make does not miss an intermediate file.
    return f"remove {name} and {name.replace('_exe.o', '.exe')}, and build again"


def recorded(objects):
    """object -> the files its deps.d names, and the refusals."""
    uses, errors = {}, []
    for name in objects:
        path = ROOT / f"{name}.facts/deps.d"
        try:
            rules = [line.partition(":") for line in path.read_text().splitlines() if line]
        except FileNotFoundError:
            errors.append(f"{name} has no {path.name}; {again(name)}")
            continue
        uses[name] = {dep for target, _, deps in rules if target == name
                      for dep in deps.split()}
        if not uses[name]:
            errors.append(f"{path.relative_to(ROOT)} names {rules[0][0] if rules else 'nothing'}, "
                          f"not {name}, so make ignores it; {again(name)}")
    return uses, errors


def would_compile(objects, *settings):
    # Not a part of the running make: no jobs, and no flags of the caller.
    env = {k: v for k, v in os.environ.items() if k not in ("MAKEFLAGS", "MFLAGS")}
    env["TAKIBI_LINUX_BUILD_LOCK_HELD"] = "1"
    changed = [word for name in CHANGED for word in ("-W", name)]
    run = subprocess.run(["make", "-n", *changed, *objects, *settings], cwd=ROOT, env=env,
                         text=True, capture_output=True)
    if run.returncode:
        sys.exit(f"FAIL linux-user-deps: make -n exited {run.returncode}: {run.stderr.strip()}")
    words = set(run.stdout.replace('"', " ").replace(";", " ").split())
    return {name for name in objects if name in words}


def main(objects):
    uses, errors = recorded(objects)
    expected = {name for name, files in uses.items() if files & set(CHANGED)}
    if not errors:
        for name in CHANGED:
            if not any(name in files for files in uses.values()):
                errors.append(f"no program uses {name}; name another file in CHANGED")
        rebuilt = would_compile(objects)
        errors += [f"{name} uses a changed file and would not be compiled again"
                   for name in sorted(expected - rebuilt)]
        errors += [f"{name} uses no changed file and would be compiled again"
                   for name in sorted(rebuilt - expected)]
        if not expected - would_compile(objects, "LINUX_USER_DEPFILES="):
            errors.append("control: without the deps.d files make compiles the same programs")
    if errors:
        for error in errors:
            print(f"FAIL linux-user-deps: {error}", file=sys.stderr)
        return 1
    report_pass("linux-user-deps",
                f"{len(uses)} objects take their prerequisites from deps.d; a change of "
                f"{' or '.join(CHANGED)} compiles the {len(expected)} programs that use it",
                objects=len(uses), expected=len(expected))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
