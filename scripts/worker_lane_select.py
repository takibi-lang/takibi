#!/usr/bin/env python3
"""Select a worker's gate lanes from the changed path classes (GitHub issue #1854, step 3).

`make worker-gates` runs the worker gate set (WORKER_GATES below) minus the
lanes this script can show the branch cannot affect. Only that target
selects: an explicit `make <lane>`, allcheck, cicheck and a land always run
what they name, and with TAKIBI_LAND_ALLCHECK set every lane is selected.

Changed paths are `git diff --name-only BASE...HEAD` plus uncommitted and
untracked changes (BASE is origin/main, or TAKIBI_SELECT_BASE). Rules, most
conservative first:

  - anything outside the classes below (kernel/, the Makefile, lib/, bin/,
    dune files, linux_user/, test/, tools, an unknown top-level path) or a
    failure to compute the diff: every lane;
  - docs only (docs/, .agents/, *.md, DECISIONS.md): langcheck;
  - scripts/ (with docs): langcheck, linuxcheck, test, slowcheck, and also
    allcheck-prebuild and kernelcheck-qemu-main unless every changed script
    is a check_* or slowcheck_* control that no other script or the Makefile
    names (a check_ module imported by a buildcheck keeps the kernel lanes).

Each selection is appended to <git-common-dir>/takibi-land/worker-selections.jsonl
(time, head, branch, commit subjects, classes, selected, skipped).
`misses` compares those records with red land logs: a red land whose
commits match a recorded selection and whose failing lane is one that
selection skipped counts as a miss.

Usage:
  worker_lane_select.py select     print the selected lanes on stdout, the
                                   skipped ones with reasons on stderr
  worker_lane_select.py misses [LAND_DIR]
Control: scripts/slowcheck_worker_lane_select.sh.
"""

from __future__ import annotations

import datetime
import json
import os
import re
import subprocess
import sys
from pathlib import Path

WORKER_GATES = ["langcheck", "linuxcheck", "test", "allcheck-prebuild", "slowcheck",
                "kernelcheck-qemu-main"]
KERNEL_LANES = ["allcheck-prebuild", "kernelcheck-qemu-main"]
ROOT = Path(__file__).resolve().parent.parent


def git(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True)


def changed_paths(base: str) -> list[str] | None:
    parts = []
    for args in (("diff", "--name-only", f"{base}...HEAD"), ("diff", "--name-only", "HEAD"),
                 ("ls-files", "--others", "--exclude-standard")):
        result = git(*args)
        if result.returncode != 0:
            return None
        parts.extend(line for line in result.stdout.splitlines() if line)
    return sorted(set(parts))


def is_doc(path: str) -> bool:
    return path.startswith(("docs/", ".agents/")) or path.endswith(".md")


def classify(paths: list[str]) -> tuple[set[str], list[str]]:
    classes, other = set(), []
    for path in paths:
        if is_doc(path):
            classes.add("docs")
        elif path.startswith("scripts/"):
            classes.add("scripts")
        else:
            classes.add("other")
            other.append(path)
    return classes, other


def named_elsewhere(script: str) -> bool:
    """True when the Makefile or another script names this script or imports it."""
    name = Path(script).name
    stem = Path(script).stem
    pattern = re.compile(rf"(?<![\w-]){re.escape(name)}|\bimport {re.escape(stem)}\b|\bfrom {re.escape(stem)} import\b")
    files = [ROOT / "Makefile", *sorted((ROOT / "scripts").glob("*"))]
    for path in files:
        if not path.is_file() or path.name == name:
            continue
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if pattern.search(text):
            return True
    return False


def select(paths: list[str] | None, env=os.environ) -> tuple[list[str], dict[str, str], list[str]]:
    """Return (selected, skipped lane -> reason, classes)."""
    if env.get("TAKIBI_LAND_ALLCHECK"):
        return list(WORKER_GATES), {}, ["land"]
    if paths is None:
        return list(WORKER_GATES), {}, ["unknown"]
    classes, other = classify(paths)
    if "other" in classes:
        return list(WORKER_GATES), {}, sorted(classes)
    if classes <= {"docs"}:
        skipped = {lane: "only documentation changed" for lane in WORKER_GATES if lane != "langcheck"}
        return ["langcheck"], skipped, sorted(classes) or ["none"]
    scripts = [p for p in paths if p.startswith("scripts/")]
    controls_only = all(
        re.fullmatch(r"scripts/(check|slowcheck)_[\w.-]+", p) and not named_elsewhere(p)
        for p in scripts)
    if controls_only:
        skipped = {lane: "only check_/slowcheck_ controls named by no other script or recipe changed"
                   for lane in KERNEL_LANES}
        return [lane for lane in WORKER_GATES if lane not in skipped], skipped, sorted(classes)
    return list(WORKER_GATES), {}, sorted(classes)


def selections_file() -> Path:
    override = os.environ.get("TAKIBI_SELECT_RECORD")
    if override:
        return Path(override)
    common = git("rev-parse", "--git-common-dir").stdout.strip()
    return (ROOT / common).resolve() / "takibi-land" / "worker-selections.jsonl"


def subjects(rev_range: str) -> list[str]:
    result = git("log", "--format=%s", rev_range)
    return result.stdout.splitlines() if result.returncode == 0 else []


def cmd_select() -> int:
    base = os.environ.get("TAKIBI_SELECT_BASE", "origin/main")
    paths = changed_paths(base)
    selected, skipped, classes = select(paths)
    for lane, reason in skipped.items():
        print(f"worker-gates: skip {lane}: {reason} (classes: {','.join(classes)})", file=sys.stderr)
    print(f"worker-gates: run {' '.join(selected)}", file=sys.stderr)
    record = {
        "time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "head": git("rev-parse", "HEAD").stdout.strip(),
        "branch": git("rev-parse", "--abbrev-ref", "HEAD").stdout.strip(),
        "subjects": subjects(f"{base}..HEAD"), "classes": classes,
        "paths": len(paths) if paths is not None else None,
        "selected": selected, "skipped": skipped,
    }
    path = selections_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as out:
        out.write(json.dumps(record) + "\n")
    print(" ".join(selected))
    return 0


def failing_lanes(log: Path) -> set[str]:
    lanes = set()
    for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
        m = re.match(r"FAIL ([a-z0-9][a-z0-9_.-]*)", line)
        if m:
            lanes.add(m.group(1).rstrip(":"))
    return lanes


def lane_covers(skipped: str, failed: str) -> bool:
    if skipped == failed:
        return True
    # kernelcheck-qemu-main and allcheck-prebuild stand for the kernel
    # build and QEMU lanes a worker runs; a land red in one of those is a
    # possible miss of the skipped worker lane.
    return failed.startswith(("kernelcheck-", "kernelbuild", "buildcheck-")) and skipped in KERNEL_LANES


def cmd_misses(land_dir: Path) -> int:
    path = selections_file()
    records = []
    if path.exists():
        records = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    reds = checked = misses = 0
    for log in sorted(land_dir.glob("allcheck-*.log")):
        text = log.read_text(encoding="utf-8", errors="replace")
        if "land: phase exit 1" not in text:
            continue
        reds += 1
        sha = re.sub(r"-\d+$", "", log.stem[len("allcheck-"):])
        land_subjects = subjects(f"origin/main..{sha}") or subjects(f"{sha}~1..{sha}")
        failed = failing_lanes(log)
        for record in records:
            if not record.get("skipped") or not record.get("subjects"):
                continue
            if not set(record["subjects"]) <= set(land_subjects):
                continue
            checked += 1
            hit = sorted({f"{s}<-{f}" for s in record["skipped"] for f in failed if lane_covers(s, f)})
            if hit:
                misses += 1
                print(f"MISS {sha[:12]}: worker {record['head'][:12]} skipped {', '.join(hit)}")
    print(f"worker-lane-select misses: {misses} of {checked} matched selections with skips, over {reds} red lands")
    return 0


def main(argv: list[str]) -> int:
    if argv[:1] == ["select"]:
        return cmd_select()
    if argv[:1] == ["misses"]:
        land = Path(argv[1]) if len(argv) > 1 else selections_file().parent
        return cmd_misses(land)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
