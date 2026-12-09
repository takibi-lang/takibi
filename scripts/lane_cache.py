#!/usr/bin/env python3
"""Reuse a green allcheck lane verdict when every declared input is unchanged.

GitHub issue #1555, stage 2 (maintainer decisions D4, 2026-12-09):

  - Only lanes on the explicit allowlist "cacheable" in
    scripts/lane_inputs.json may reuse a verdict, and only QEMU lanes may be
    on it. kernelcheck-rpi5 and any board lane run on every land: the board
    and its firmware are inputs no hash covers.
  - A lane must also carry a "witness" (a traced green run checked against
    its inventory); an allowlisted lane without one is refused, because its
    key would cover only the shared inputs.
  - Verdicts live in this clone only, under .git/takibi-land/verdicts/, one
    file per lane (the newest green), written by the land after a green
    allcheck. A verdict is reused only on an exact key match and only when
    its recorded source commit is an ancestor of the tested commit, so a
    hand-written verdict naming a commit that never passed the land is
    refused.
  - TAKIBI_LAND_FULL=1 refuses every reuse (the forced full run).

Commands:
  lookup LANE KEY TESTED   exit 0 and print the reuse line when the verdict
                           may be reused; exit 1 (with the reason) otherwise.
  record LANE KEY COMMIT   store COMMIT's green verdict for LANE.
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
HARDWARE = re.compile(r"rpi5|fpga|hwcheck|board", re.IGNORECASE)


def _git(repo, *args):
    return subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True)


def verdict_dir(repo=REPO):
    common = _git(repo, "rev-parse", "--git-common-dir").stdout.strip()
    return (repo / common).resolve() / "takibi-land" / "verdicts"


def eligible(inv, lane):
    """Return None when LANE may reuse a verdict, else the reason it may not."""
    if HARDWARE.search(lane):
        return "hardware lane, never cached (#1555 D4 point 1)"
    if lane not in inv.get("cacheable", []):
        return "not on the cacheable allowlist"
    entry = inv.get("lanes", {}).get(lane)
    if not entry or not entry.get("witness"):
        return "no traced witness for its inventory"
    return None


def lookup(inv, lane, key, tested, repo=REPO, env=os.environ):
    if env.get("TAKIBI_LAND_FULL") == "1":
        return False, "TAKIBI_LAND_FULL=1"
    reason = eligible(inv, lane)
    if reason:
        return False, reason
    path = verdict_dir(repo) / f"{lane}.json"
    try:
        verdict = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False, "no recorded verdict"
    if verdict.get("lane") != lane or verdict.get("status") != "green":
        return False, "recorded verdict is not a green verdict of this lane"
    if verdict.get("key") != key:
        return False, "key changed"
    commit = verdict.get("commit", "")
    if not re.fullmatch(r"[0-9a-f]{40}", commit) or _git(
            repo, "merge-base", "--is-ancestor", commit, tested).returncode != 0:
        return False, "recorded commit is not an ancestor of the tested commit"
    return True, f"lane-cache: reuse {lane} key={key} from {commit}"


def record(inv, lane, key, commit, repo=REPO):
    if eligible(inv, lane):
        return False
    directory = verdict_dir(repo)
    directory.mkdir(parents=True, exist_ok=True)
    tmp = directory / f".{lane}.{os.getpid()}.tmp"
    tmp.write_text(json.dumps({"lane": lane, "key": key, "commit": commit,
                               "status": "green"}) + "\n", encoding="utf-8")
    tmp.replace(directory / f"{lane}.json")
    return True


def main(argv):
    inv = json.loads((REPO / "scripts" / "lane_inputs.json").read_text(encoding="utf-8"))
    if len(argv) == 4 and argv[0] == "lookup":
        ok, line = lookup(inv, argv[1], argv[2], argv[3])
        print(line if ok else f"lane-cache: run {argv[1]}: {line}")
        return 0 if ok else 1
    if len(argv) == 4 and argv[0] == "record":
        return 0 if record(inv, *argv[1:]) else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
