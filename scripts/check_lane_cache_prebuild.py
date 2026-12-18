#!/usr/bin/env python3
"""Every keyed build output a cacheable lane builds is built by the prebuild.

GitHub issue #1861. scripts/lane_cache.py hashes a lane inventory once per
land, when the first lane begins, and rehashes it after a green allcheck;
a verdict whose key moved in between is not recorded. Since #1801
(2026-12-17) kernelcheck-dma-qemu's recipe built
kernel/build/user/ext2-fixtures.img itself, after the key was taken. Every
land that rebuilt the shell ext2 image therefore rewrote the fixture image
during the lanes, and every QEMU lane printed "its inputs changed during the
run": 0 verdicts recorded on every land from 2026-12-17 23:14 on (one
exception, a land that left the shell image untouched). The land queue was
blamed first; plain lands showed the same.

So: walk Make's own database (`make -pnq`, nothing is built) from every
cacheable lane in scripts/lane_inputs.json, through prerequisites and the
`$(MAKE) <goals>` its recipes run, and require every file under that lane's
keyed artifact directories to be reachable the same way from
`allcheck-prebuild`, which runs before any lane begins.

Exit code only (0 = pass, 1 = fail).
"""

import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pass_line import report_pass  # noqa: E402

PREBUILD = "allcheck-prebuild"
VARIABLE = re.compile(r"^([A-Za-z_][A-Za-z0-9_.-]*) :?= ?(.*)$")
RULE = re.compile(r"^([^#\t:=][^:=]*?):{1,2}(?!=)\s*(.*)$")
REFERENCE = re.compile(r"\$\(([A-Za-z_][A-Za-z0-9_.-]*)\)")
SEPARATOR = re.compile(r"&&|\|\||;|\||\)")


def parse(db):
    """({variable: value}, {target: (prerequisites, recipe lines)})."""
    variables, rules = {}, {}
    current = None
    for line in db.splitlines():
        if line.startswith("\t") and current is not None:
            rules[current][1].append(line[1:])
            continue
        if not line or line.startswith("#"):
            if not line:
                current = None
            continue
        match = VARIABLE.match(line)
        if match:
            variables.setdefault(match.group(1), match.group(2))
            current = None
            continue
        match = RULE.match(line)
        if match and "=" in match.group(2):  # a target-specific variable
            current = None
            continue
        if match:
            prereqs = match.group(2).split(";")[0].replace("|", " ").split()
            for target in match.group(1).split():
                entry = rules.setdefault(target, ([], []))
                entry[0].extend(prereqs)
            current = match.group(1).split()[0] if len(match.group(1).split()) == 1 else None
    return variables, rules


def expand(text, variables, target, depth=0):
    text = text.replace("$@", target)
    if depth > 20:
        return text
    expanded = REFERENCE.sub(lambda m: variables.get(m.group(1), m.group(0))
                             if m.group(1) != "MAKE" else m.group(0), text)
    return expanded if expanded == text else expand(expanded, variables, target, depth + 1)


def make_goals(recipe_line, variables, target):
    """The goals of each `$(MAKE) ...` in one recipe line."""
    goals = []
    for chunk in recipe_line.split("$(MAKE)")[1:]:
        words = SEPARATOR.split(expand(chunk, variables, target))[0].split()
        goals += [w for w in words if not w.startswith("-") and "=" not in w and "$" not in w]
    return goals


def closure(root, variables, rules):
    seen, todo = set(), [root]
    while todo:
        target = todo.pop()
        if target in seen:
            continue
        seen.add(target)
        prereqs, recipe = rules.get(target, ([], []))
        todo += prereqs
        for line in recipe:
            todo += make_goals(line, variables, target)
    return seen


def problems(db, inv):
    variables, rules = parse(db)
    prebuilt = closure(PREBUILD, variables, rules)
    found, lanes = [], 0
    for lane in inv.get("cacheable", []):
        if lane not in rules:
            found.append(f"cacheable lane {lane} has no Make rule")
            continue
        lanes += 1
        entry = inv.get("lanes", {}).get(lane) or inv.get("qemu_default", {})
        roots = entry.get("artifacts", [])
        for path in sorted(closure(lane, variables, rules)):
            if any(path.startswith(root) for root in roots) and path not in prebuilt:
                found.append(f"{lane} builds {path} during the lanes, after the lane-cache "
                             f"key is taken, but {PREBUILD} does not build it; add it to "
                             f"the prebuild so the run's key covers it (#1861)")
    return found, lanes


def database(repo):
    return subprocess.run(["make", "-pnq", "-f", "Makefile", ".takibi-no-such-goal"],
                          cwd=repo, capture_output=True, text=True).stdout


def main():
    repo = Path(__file__).resolve().parent.parent
    inv = json.loads((repo / "scripts" / "lane_inputs.json").read_text(encoding="utf-8"))
    found, lanes = problems(database(repo), inv)
    for line in found:
        print(f"FAIL lane-cache-prebuild: {line}")
    if found:
        return 1
    report_pass("lane-cache-prebuild",
                f"every keyed build output of {lanes} cacheable lanes is built by "
                f"{PREBUILD}, before the lane-cache key is taken", lanes=lanes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
