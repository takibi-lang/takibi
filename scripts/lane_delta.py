#!/usr/bin/env python3
"""Estimate a branch's allcheck lane CPU delta before land (GitHub issue #1569).

check_lane_budget.py measures the last GREEN allcheck, so a branch that grows
a lane is seen only after it lands: the #1481 land pushed the kept receipts
to 15785 CPU s, past the 15000 budget, and every later land precheck was red.
This tool looks before land. From the branch diff against a base (default
origin/main) and the kept green receipts it lists

  added    lanes allcheck runs at the head but not at the base
  removed  lanes allcheck runs at the base but not at the head
  changed  a lane with an input inventory (scripts/lane_inputs.json, the
           #1555 cacheable lanes) whose inventory hash differs between base
           and head (#1576); any other lane whose Makefile definition (the
           lane's recipe and the recipes it reaches through `$(MAKE) target`)
           differs, or whose definition names a scripts/ file the branch
           changes

and projects the allcheck CPU total: the kept green total, less each removed
lane's receipt, with each added or changed lane taken from `--measured DIR`
(receipts of the same JSONL shape, for example a solo run with
TAKIBI_LANE_TIMING_DIR set) when it has one. An added lane with no measured
receipt has no figure, so the projection is then a lower bound and says so;
a changed lane with none keeps its green figure and is flagged.

The inventory hash is taken from the two commits' trees, not from a built
worktree: it covers the inventory entry itself and the blob of every tracked
file its patterns match, so a script a lane reaches only indirectly counts.
Build outputs (the entry's artifacts, and inputs under kernel/build/) are not
in a tree; they stand for every path in ARTIFACT_SOURCES, so a kernel or
compiler source change marks every inventoried lane. That over-marks a change
that leaves the built images byte-identical, which the land cache would
reuse; tools and environment variables are not branch inputs and are left out.

What it cannot see: for a lane with no inventory, a change outside the lane
definitions (kernel, compiler, linux_user sources, or a script reached only
indirectly) can move it; such paths are counted and named as unprojected. A solo receipt is not an
allcheck receipt either (contention inflates CPU too, about 13 % in the
#1198 measurement), so a projection near the budget is a warning, not proof.

Exit status: 0 when the projection is within the budget (or there is no kept
green copy to project from), 1 when it is over, 2 on a usage or read error.
`--strict` also fails an added lane with no measured receipt. Read-only: it
never writes the budget or the kept receipts.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys

import hashlib

import lane_inputs
from check_lane_budget import LANE_CPU_SECONDS_LIMIT, green_dir, lane_cpu_seconds, prev_dir

# The lanes allcheck runs are reached from these targets (Makefile allcheck).
ROOTS = ("allcheck-prebuild", "modelcheck", "langcheck", "slowcheck", "test",
         "linuxcheck", "kernelcheck")
# Paths whose change can move any lane but that no lane definition names.
BROAD_PREFIXES = ("kernel/", "linux_user/", "lib/", "bin/", "compiler/", "test/",
                  "dune", "Makefile")


# Tracked paths a build output (an inventory's artifacts, kernel/build/...)
# is made from: the kernel tree and the compiler that builds it.
ARTIFACT_SOURCES = ("kernel/", "lib/", "bin/", "dune-project", "takibi.opam")
BUILD_OUTPUT = "kernel/build/"


def artifact_source(path: str) -> bool:
    return (path.startswith(ARTIFACT_SOURCES) and not path.startswith(BUILD_OUTPUT)) \
        or path == "dune" or path.endswith("/dune")


def inventory_hashes(inv: dict, tree: dict[str, str]) -> dict[str, str]:
    """Cacheable lane -> hash of its inventory over one commit's tree.

    `tree` maps each tracked path to its blob id (`git ls-tree -r`). Lanes
    sharing an inventory share the hash, computed once.
    """
    by_name: dict[str, str] = {}
    out: dict[str, str] = {}
    sources = sorted(p for p in tree if artifact_source(p))
    for lane in inv.get("cacheable", []):
        name = lane_inputs.inventory_name(inv, lane)
        if name not in by_name:
            entry = lane_inputs.entry_of(inv, lane)
            patterns = inv.get("shared", []) + entry.get("inputs", [])
            digest = hashlib.sha256(json.dumps(
                [name, inv.get("shared", []), entry], sort_keys=True).encode())
            for path in sorted(tree):
                if lane_inputs._matches(path, patterns):
                    digest.update(f"file {path} {tree[path]}\n".encode())
            if entry.get("artifacts") or any(p.startswith(BUILD_OUTPUT) for p in patterns):
                for path in sources:
                    digest.update(f"source {path} {tree[path]}\n".encode())
            by_name[name] = digest.hexdigest()
        out[lane] = by_name[name]
    return out


def parse(text: str) -> tuple[dict[str, list[str]], dict[str, list[str]], dict[str, str]]:
    """(variables, target -> prerequisites, target -> recipe text)."""
    joined = re.sub(r"\\\n", " ", text)
    variables: dict[str, list[str]] = {}
    deps: dict[str, list[str]] = {}
    recipes: dict[str, str] = {}
    current: str | None = None
    for line in joined.splitlines():
        if line.startswith("\t"):
            if current is not None:
                recipes[current] = recipes.get(current, "") + line.strip() + "\n"
            continue
        current = None
        if not line.strip() or line.startswith("#"):
            continue
        var = re.match(r"^([A-Z_0-9]+)\s*:?=(.*)$", line)
        if var:
            variables[var.group(1)] = var.group(2).split()
            continue
        rule = re.match(r"^([a-z0-9_][a-z0-9_-]*)\s*:(?!=)(.*)$", line)
        if rule:
            body = rule.group(2)
            if re.match(r"\s*(override\s+)?(export\s+)?[A-Za-z_]+\s*:?=", body):
                continue  # a target-specific variable, not a prerequisite list
            current = rule.group(1)
            deps.setdefault(current, []).extend(body.split(";")[0].split())
    return variables, deps, recipes


def expand(tokens: list[str], variables: dict[str, list[str]], depth: int = 0) -> list[str]:
    out: list[str] = []
    for token in tokens:
        ref = re.fullmatch(r"\$\(([A-Z_0-9]+)\)", token)
        if ref and depth < 8:
            out.extend(expand(variables.get(ref.group(1), []), variables, depth + 1))
        else:
            out.append(token)
    return out


def called(recipe: str) -> list[str]:
    """Targets a recipe runs through `$(MAKE) [VAR=value ...] target ...`."""
    names: list[str] = []
    for match in re.finditer(r"\$\(MAKE\)((?:\s+[^\s;|&'\"]+)+)", recipe):
        for token in match.group(1).split():
            if "=" in token or token.startswith("-"):
                continue
            if re.fullmatch(r"[a-z0-9_][a-z0-9_-]*", token):
                names.append(token)
            else:
                break
    return names


def lanes(text: str) -> dict[str, str]:
    """Lane name -> definition text, for every receipt allcheck writes."""
    variables, deps, recipes = parse(text)
    seen: set[str] = set()
    stack = list(ROOTS)
    while stack:
        name = stack.pop()
        if name in seen or (name not in deps and name not in recipes):
            continue
        seen.add(name)
        stack.extend(expand(deps.get(name, []), variables))
        stack.extend(called(recipes.get(name, "")))

    def definition(name: str, depth: int = 0) -> str:
        recipe = recipes.get(name, "")
        parts = [f"{name}:\n{recipe}"]
        if depth < 4:
            parts += [definition(sub, depth + 1) for sub in called(recipe)
                      if sub.startswith("_")]
        return "".join(parts)

    found: dict[str, str] = {}
    for name in sorted(seen):
        recipe = recipes.get(name, "")
        if re.search(r"run_lane\.sh \$@", recipe):
            found[name] = definition(name)
        for begun in re.findall(r"lane_timing\.sh begin ([A-Za-z0-9_.-]+)", recipe):
            found[begun] = definition(name)
        concurrent = recipe.split("run_concurrent_checks.sh", 1)
        if len(concurrent) == 2:
            for lane, command in re.findall(r"([a-z][a-z0-9-]*)\s+'([^']*)'", concurrent[1]):
                found[lane] = f"{lane}:\n{command}\n"
    if not found:
        raise ValueError("no allcheck lane found in the Makefile")
    return found


def receipts(directory: pathlib.Path) -> dict[str, float]:
    """Lane -> CPU seconds; refuses what lane_cpu_seconds refuses."""
    if lane_cpu_seconds(directory) is None:
        return {}
    costs: dict[str, float] = {}
    for path in sorted(directory.glob("*.jsonl")):
        for line in path.read_text().splitlines():
            if line.strip():
                record = json.loads(line)
                costs[record["lane"]] = costs.get(record["lane"], 0.0) + float(record["cpu"])
    return costs


def estimate(base: dict[str, str], head: dict[str, str], changed_paths: list[str],
             green: dict[str, float], measured: dict[str, float],
             limit: float = LANE_CPU_SECONDS_LIMIT,
             base_inv: dict[str, str] | None = None,
             head_inv: dict[str, str] | None = None) -> dict:
    """`base_inv`/`head_inv`: inventory hashes (inventory_hashes) per lane."""
    base_inv, head_inv = base_inv or {}, head_inv or {}
    added = sorted(set(head) - set(base))
    removed = sorted(set(base) - set(head))
    changed: dict[str, list[str]] = {}
    scripts = [p for p in changed_paths if p.startswith("scripts/")]
    for lane in sorted(set(base) & set(head)):
        why = []
        if lane in base_inv or lane in head_inv:
            if base_inv.get(lane) != head_inv.get(lane):
                changed[lane] = ["inventory"]
            continue
        if base[lane] != head[lane]:
            why.append("definition")
        why += [p for p in scripts if p in head[lane] or p in base[lane]]
        if why:
            changed[lane] = why
    named = {p for lane in changed.values() for p in lane}
    broad = sorted(p for p in changed_paths
                   if p not in named and p.startswith(BROAD_PREFIXES))
    total = sum(green.values())
    rows, unknown = [], []
    for lane in removed:
        old = green.get(lane, 0.0)
        total -= old
        rows.append(("removed", lane, old, 0.0, "kept green receipt"))
    for lane in added:
        if lane in measured:
            total += measured[lane]
            rows.append(("added", lane, 0.0, measured[lane], "measured"))
        else:
            unknown.append(lane)
            rows.append(("added", lane, 0.0, None, "no measured receipt"))
    for lane, why in changed.items():
        old = green.get(lane, 0.0)
        if lane in measured:
            total += measured[lane] - old
            rows.append(("changed", lane, old, measured[lane], "measured; " + ", ".join(why)))
        else:
            rows.append(("changed", lane, old, None, "green figure kept; " + ", ".join(why)))
    return {"rows": rows, "green": sum(green.values()), "projected": total,
            "limit": limit, "unknown": unknown, "broad": broad,
            "over": total > limit}


def report(result: dict, out=sys.stdout) -> None:
    for kind, lane, old, new, note in result["rows"]:
        new_text = "?" if new is None else f"{new:.0f}"
        print(f"lane-delta: {kind:<7} {lane}: {old:.0f} -> {new_text} CPU s ({note})", file=out)
    if not result["rows"]:
        print("lane-delta: the branch adds, removes and changes no allcheck lane", file=out)
    if result["broad"]:
        shown = ", ".join(result["broad"][:5]) + (" ..." if len(result["broad"]) > 5 else "")
        print(f"lane-delta: WARN {len(result['broad'])} changed paths outside every lane "
              f"definition may move any lane, not projected: {shown}", file=out)
    bound = " (lower bound: an added lane has no measured receipt)" if result["unknown"] else ""
    delta = result["projected"] - result["green"]
    print(f"lane-delta: estimated branch delta {delta:+.0f} CPU s{bound}", file=out)
    print(f"lane-delta: projected {result['projected']:.0f} of at most "
          f"{result['limit']:.0f} CPU s, from the kept green {result['green']:.0f}{bound}",
          file=out)


def drift(prev: dict[str, float], green: dict[str, float], shown: int = 8) -> list[str]:
    """Per-lane CPU change from the previous kept green run to the last one
    (GitHub issue #1598): when the last green run grew, the lanes that moved
    most are named, largest first. Empty with no previous copy."""
    if not prev:
        return []
    order = sorted(set(prev) | set(green),
                   key=lambda lane: (-abs(green.get(lane, 0.0) - prev.get(lane, 0.0)), lane))
    total = sum(green.values()) - sum(prev.values())
    lines = [f"lane-delta: last green {sum(green.values()):.0f} CPU s against the "
             f"previous green {sum(prev.values()):.0f} ({total:+.0f})"]
    for lane in order[:shown]:
        old, new = prev.get(lane), green.get(lane)
        change = (new or 0.0) - (old or 0.0)
        old_text = "absent" if old is None else f"{old:.0f}"
        new_text = "absent" if new is None else f"{new:.0f}"
        lines.append(f"lane-delta: green drift {lane}: {old_text} -> {new_text} CPU s ({change:+.0f})")
    return lines


def git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def revision_inputs(rev: str) -> tuple[dict, dict[str, str]]:
    """(inventory, path -> blob id) at a commit; no inventory before #1555."""
    try:
        inv = json.loads(git("show", f"{rev}:scripts/lane_inputs.json"))
    except subprocess.CalledProcessError:
        inv = {}
    tree: dict[str, str] = {}
    for line in git("ls-tree", "-r", "-z", rev).split("\0"):
        if line:
            meta, path = line.split("\t", 1)
            tree[path] = meta.split()[2]
    return inv, tree


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--green", type=pathlib.Path, help="kept green receipts")
    parser.add_argument("--prev", type=pathlib.Path,
                        help="previous kept green receipts (default: the green copy's .prev)")
    parser.add_argument("--measured", type=pathlib.Path, help="receipts for added/changed lanes")
    parser.add_argument("--strict", action="store_true",
                        help="fail an added lane with no measured receipt")
    args = parser.parse_args(argv)
    try:
        green_path = args.green or green_dir()
        green = receipts(green_path) if green_path is not None else {}
        prev_path = args.prev or (prev_dir(green_path) if green_path is not None else None)
        prev = receipts(prev_path) if prev_path is not None else {}
        measured = receipts(args.measured) if args.measured else {}
        merge = git("merge-base", args.base, args.head).strip()
        base = lanes(git("show", f"{merge}:Makefile"))
        head = lanes(git("show", f"{args.head}:Makefile"))
        paths = git("diff", "--name-only", merge, args.head).split()
        base_inv = inventory_hashes(*revision_inputs(merge))
        head_inv = inventory_hashes(*revision_inputs(args.head))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"FAIL lane-delta: {error}")
        return 2
    if not green:
        print("lane-delta: no kept green receipts to project from; nothing measured")
        return 0
    result = estimate(base, head, paths, green, measured,
                      base_inv=base_inv, head_inv=head_inv)
    report(result)
    for line in drift(prev, green):
        print(line)
    if result["over"]:
        print("FAIL lane-delta: the projected allcheck CPU total is over the budget; "
              "fold the case into an existing lane (docs/LANE_INVENTORY.md) or "
              "take the decision to the maintainer")
        return 1
    if args.strict and result["unknown"]:
        print(f"FAIL lane-delta: no measured receipt for {', '.join(result['unknown'])}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
