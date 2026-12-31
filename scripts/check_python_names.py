#!/usr/bin/env python3
"""Every name that a scripts/*.py file reads is defined somewhere.

`scripts/ext2_host.py replay` ended in a NameError for two months: an edit
meant for one loop also reached another function, where the name does not
exist. Python finds such a name only when the line runs, and no lane ran it.

A name read as a global must be bound at module level, be declared `global`
and assigned in some function, or be a builtin. The standard library's
symtable gives the scopes, as the interpreter sees them. This does not say
that the name is bound before the line runs, and it does not look at
attributes. A file with `from x import *` is refused, because its names
cannot be known here.

The planted controls run first, in this process.
"""

import builtins
import pathlib
import symtable
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
# __conditional_annotations__: Python 3.14 makes it itself in a module that
# annotates a name inside a block (PEP 649); no source binds it.
KNOWN = set(dir(builtins)) | {"__file__", "__conditional_annotations__"}

# (source, the names that must be reported)
CONTROLS = [
    # the defect: another function's local
    ("def a():\n    n = 1\n    return n\ndef b(x):\n    return x[n:]\n", ["n"]),
    ("print(missing)\n", ["missing"]),
    ("class C:\n    def m(self):\n        return [gone for _ in self]\n", ["gone"]),
    ("from os import *\n", ["*"]),
    # accepted: defined later, set through `global`, closures, builtins
    ("def a():\n    return later\nlater = 1\n", []),
    ("def a():\n    global g\n    g = 1\ndef b():\n    return g\n", []),
    ("def a(n):\n    return lambda: [n + i for i in range(len(__file__))]\n", []),
    ("import os.path as p\ntry:\n    p\nexcept OSError as e:\n    print(e)\n", []),
    ("class C:\n    k = 1\n    j = k\n    def m(self):\n        return __class__\n", []),
    ("try:\n    n: int = 1\nexcept OSError:\n    n = 2\n", []),
]


def tables(top):
    yield top
    for child in top.get_children():
        yield from tables(child)


def undefined(source, path):
    """[(line of the scope, scope name, name)] that nothing defines."""
    scopes = list(tables(symtable.symtable(source, path, "exec")))
    top = scopes[0]
    bound = set(KNOWN)
    reads = []
    for scope in scopes:
        # get_globals() is cheap; a Symbol for every name of every function
        # doubles the time of the check.
        names = scope.get_globals() if scope.get_type() == "function" \
            else scope.get_identifiers()
        for name in names:
            if scope is not top and name in bound:
                continue
            symbol = scope.lookup(name)
            if (scope is top or symbol.is_declared_global()) and \
                    (symbol.is_assigned() or symbol.is_imported()):
                bound.add(name)
            elif symbol.is_referenced() and (scope is top or symbol.is_global()):
                reads.append((scope.get_lineno(), scope.get_name(), name))
    found = []
    # A star import leaves no symbol, so look for the statement.
    if any(line.lstrip().startswith("from ") and line.split("#")[0].rstrip().endswith("import *")
           for line in source.splitlines()):
        found.append((1, "top", "*"))
    # A name may be bound by a scope that comes after its reader.
    found += [read for read in reads if read[2] not in bound]
    return found


def main():
    for source, expected in CONTROLS:
        got = [name for _line, _scope, name in undefined(source, "control")]
        if got != expected:
            sys.exit(f"FAIL python-names: control reported {got}, not {expected}:\n{source}")
    files = sorted((ROOT / "scripts").glob("*.py"))
    failed = False
    for path in files:
        relative = path.relative_to(ROOT)
        for line, scope, name in undefined(path.read_text(encoding="utf-8"), str(relative)):
            failed = True
            print(f"FAIL python-names: {relative}: `{name}` is read in `{scope}` "
                  f"(from line {line}) and nothing defines it", file=sys.stderr)
    if failed:
        sys.exit(1)
    report_pass("python-names", f"{len(files)} scripts read only names that they define; "
                f"{len(CONTROLS)} planted controls", files=len(files))


if __name__ == "__main__":
    main()
