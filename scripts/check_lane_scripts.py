#!/usr/bin/env python3
"""Every script a cacheable QEMU lane executes is in its key (GitHub issue #1555, D41).

The lane key hashes a checked-in list of scripts/ files (qemu_default's
"scripts" in scripts/lane_inputs.json, plus "shared" and a narrow lane's own
"inputs"), not the whole of scripts/. A script a lane runs but the key omits
would let a land reuse a verdict that the edited script might have turned red.
scripts/lane_scripts.py derives, statically from the Makefile, the scripts
each lane executes; this gate fails when:

  - a derived file is not covered by the lane's key patterns (named with the
    reference that needs it); or
  - qemu_default's list holds a file the derivation no longer needs, so the
    list stays exactly what `python3 scripts/lane_scripts.py update` writes.

Controls on a scratch tree check that the derivation follows a sub-make
recipe, a make variable, a shell call by basename, a Python import, a script's
own make invocation, and that it ignores the lane's prerequisites, comments,
docstrings and prose that only mentions make. A list missing one needed file
is refused, naming it.

Exit code only (0 = pass, 1 = fail).
"""

import json
import os
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_inputs  # noqa: E402
import lane_scripts  # noqa: E402
from pass_line import report_pass  # noqa: E402

# GitHub issue #1389: it imports the lane cache's key module, so it clears
# the land's variables.
os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)

FAILURES = []
CHECKED = []


def expect(name, condition):
    CHECKED.append(name)
    if not condition:
        FAILURES.append(name)


def uncovered(inv, lane, derived):
    patterns = lane_inputs._patterns(inv, lane)
    return {rel: why for rel, why in derived.items() if not lane_inputs._matches(rel, patterns)}


def audit(inv, deriver):
    """Return the failure lines for inventory INV."""
    lines = []
    for lane in inv.get("cacheable", []):
        for rel, why in sorted(uncovered(inv, lane, deriver.derive(lane)).items()):
            lines.append(f"{lane} executes {rel} (needed by {why}), which its key omits")
    # An artifact left out of the key must be one no lane reads.
    for item in inv.get("qemu_default", {}).get("artifact_ignore", []):
        word = item["glob"].rsplit("/", 1)[-1].strip("*")
        for lane in inv.get("cacheable", []):
            for rel in deriver.derive(lane):
                body = deriver.body(rel) if rel not in lane_scripts.NOT_SCANNED else None
                if body and word in body:
                    lines.append(f"{lane} executes {rel}, which names {word},"
                                 " an artifact the key ignores")
    needed = lane_scripts.required_default(inv, deriver)
    for rel in inv.get("qemu_default", {}).get("scripts", []):
        if rel not in needed:
            lines.append(f"qemu_default lists {rel}, which no lane executes")
    if lines:
        lines.append("regenerate with: python3 scripts/lane_scripts.py update")
    return lines


MAKEFILE = """\
RUNNER := scripts/r.sh

lane-q: build-only
\t@bash scripts/run_lane.sh $@ $(MAKE) _lane-q

_lane-q:
\t@bash scripts/a.sh
\t@bash $(RUNNER)

build-only:
\t@python3 scripts/build_step.py

sub:
\t@python3 scripts/sub_step.py

somebody:
\t@python3 scripts/prose_target.py
"""

FILES = {
    "scripts/run_lane.sh": "exec \"$@\"\n",
    "scripts/a.sh": ("# scripts/comment_only.py is named in a comment only\n"
                     "python3 \"$(dirname \"$0\")/b.py\"\n"
                     "echo \"run make somebody look\"\n"
                     "if true; then make sub; fi\n"),
    "scripts/b.py": ('#!/usr/bin/env python3\n"""Docstring naming docstring_only.py."""\n'
                     "import c\n"),
    "scripts/c.py": "X = 1\n",
    "scripts/r.sh": "true\n",
    "scripts/build_step.py": "",
    "scripts/sub_step.py": "",
    "scripts/prose_target.py": "",
    "scripts/comment_only.py": "",
    "scripts/docstring_only.py": "",
}


def controls():
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        for rel, text in FILES.items():
            (repo / rel).parent.mkdir(parents=True, exist_ok=True)
            (repo / rel).write_text(text, encoding="utf-8")
        deriver = lane_scripts.Deriver(MAKEFILE, repo)
        got = set(deriver.derive("lane-q"))
        for rel, why in [("scripts/a.sh", "a sub-make recipe"),
                         ("scripts/r.sh", "a make variable"),
                         ("scripts/b.py", "a shell call by basename"),
                         ("scripts/c.py", "a Python import"),
                         ("scripts/sub_step.py", "a script's own make call")]:
            expect(f"derivation follows {why}", rel in got)
        for rel, why in [("scripts/build_step.py", "the lane's own prerequisite"),
                         ("scripts/comment_only.py", "a comment"),
                         ("scripts/docstring_only.py", "a docstring"),
                         ("scripts/prose_target.py", "prose that mentions make")]:
            expect(f"derivation ignores {why}", rel not in got)
        inv = {"cacheable": ["lane-q"], "shared": ["scripts/run_lane.sh"], "lanes": {},
               "qemu_default": {"inputs": [], "scripts": sorted(got - {"scripts/run_lane.sh"})}}
        expect("a complete list passes", not uncovered(inv, "lane-q", deriver.derive("lane-q")))
        inv["qemu_default"]["scripts"].remove("scripts/c.py")
        missing = uncovered(inv, "lane-q", deriver.derive("lane-q"))
        expect("a list missing a needed script is refused, naming it",
               list(missing) == ["scripts/c.py"] and "scripts/b.py" in missing["scripts/c.py"])


def main():
    controls()
    inv = lane_inputs.load()
    deriver = lane_scripts.Deriver((lane_inputs.REPO / "Makefile").read_text(encoding="utf-8"))
    problems = audit(inv, deriver)
    expect("every script a cacheable lane executes is in its key", not problems)
    for line in problems:
        print(f"FAIL lane-scripts: {line}", file=sys.stderr)
    if FAILURES:
        for name in FAILURES:
            print(f"FAIL lane-scripts: {name}", file=sys.stderr)
        return 1
    report_pass("lane-scripts", "every script a cacheable lane executes is in its key",
                controls=len(CHECKED))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
