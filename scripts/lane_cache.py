#!/usr/bin/env python3
"""Reuse a green allcheck lane verdict when every declared input is unchanged.

GitHub issue #1555 (maintainer decisions D4, 2026-12-09):

  - Only lanes on the explicit allowlist "cacheable" in
    scripts/lane_inputs.json may reuse a verdict, and only QEMU lanes may be
    on it. kernelcheck-rpi5 and any board lane run on every land: the board
    and its firmware are inputs no hash covers.
  - A lane without a narrow inventory of its own is keyed by the coarse,
    conservative "qemu_default" inventory. No lane is traced in a land: the
    2026-12-09 probe showed strace eating kernelcheck-qemu-main's ceiling
    margin and turning it red (D4 point 2). "require_witness" can demand a
    traced witness; it is off, and the weekly full land is the backstop.
  - Verdicts live in this clone only, under .git/takibi-land/verdicts/, one
    file per lane (the newest green). A verdict is reused only on an exact
    key match and only when its recorded source commit is an ancestor of the
    tested commit, so a hand-written verdict naming a commit that never
    passed a land is refused.
  - TAKIBI_LAND_FULL=1 refuses every reuse (the forced full run).
  - Only a green allcheck records, and only the lanes it actually ran.

scripts/run_lane.sh calls `begin` when scripts/land.sh exported
TAKIBI_LANE_CACHE_TESTED and TAKIBI_LANE_CACHE_DIR; land.sh calls `commit`
after a green allcheck and `report` for its log.

Commands:
  begin LANE              exit 0 after printing the reuse line and noting the
                          lane in DIR/reused; exit 1 when the lane must run
                          (an eligible lane's key goes to DIR/pending-LANE).
  ran LANE                the lane passed: move its pending key to DIR/ran.
  commit                  record every DIR/ran lane's verdict for TESTED, after
                          rehashing each inventory once (inputs moved: none).
  report                  print the lanes reused in this run, one per line.
  full-run                exit 0 when this run reused no lane (its receipts
                          may replace the lane-budget baseline), 1 otherwise.
  lookup LANE KEY TESTED  the bare reuse decision, for diagnosis.
"""

import fcntl
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_inputs  # noqa: E402

REPO = lane_inputs.REPO
HARDWARE = re.compile(r"rpi5|fpga|hwcheck|board", re.IGNORECASE)


def _git(repo, *args):
    return subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True)


def verdict_dir(repo=REPO, env=os.environ):
    if env.get("TAKIBI_LANE_CACHE_VERDICTS"):
        return Path(env["TAKIBI_LANE_CACHE_VERDICTS"])
    common = _git(repo, "rev-parse", "--git-common-dir").stdout.strip()
    return (repo / common).resolve() / "takibi-land" / "verdicts"


def eligible(inv, lane):
    """Return None when LANE may reuse a verdict, else the reason it may not."""
    if HARDWARE.search(lane):
        return "hardware lane, never cached (#1555 D4 point 1)"
    if lane not in inv.get("cacheable", []):
        return "not on the cacheable allowlist"
    entry = inv.get("lanes", {}).get(lane) or inv.get("qemu_default")
    if not entry:
        return "no inventory"
    if inv.get("require_witness", True) and not entry.get("witness"):
        return "no traced witness for its inventory"
    return None


def lookup(inv, lane, key, tested, repo=REPO, env=os.environ):
    if env.get("TAKIBI_LAND_FULL") == "1":
        return False, "TAKIBI_LAND_FULL=1"
    reason = eligible(inv, lane)
    if reason:
        return False, reason
    path = verdict_dir(repo, env) / f"{lane}.json"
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


def record(inv, lane, key, commit, repo=REPO, env=os.environ, parts=None):
    if eligible(inv, lane):
        return False
    directory = verdict_dir(repo, env)
    directory.mkdir(parents=True, exist_ok=True)
    tmp = directory / f".{lane}.{os.getpid()}.tmp"
    verdict = {"lane": lane, "key": key, "commit": commit, "status": "green"}
    if parts is not None:
        verdict["parts"] = parts
    tmp.write_text(json.dumps(verdict) + "\n", encoding="utf-8")
    tmp.replace(directory / f"{lane}.json")
    return True


def _append(path, line):
    with open(path, "a", encoding="ascii") as out:
        out.write(line + "\n")


def begin(inv, lane, run_dir, tested, env=os.environ):
    if eligible(inv, lane):
        return False
    key, parts = run_key(inv, lane, run_dir)
    ok, line = lookup(inv, lane, key, tested, env=env)
    if ok:
        print(line, flush=True)
        _append(run_dir / "reused", f"{lane} {key}")
        return True
    if line == "key changed":
        # D41: name the components that moved, so a run of misses shows
        # whether scripts, the Makefile, the kernel images or a tool caused it.
        line += ": " + ", ".join(lane_inputs.changed(
            _recorded_parts(lane, env), parts))
    print(f"lane-cache: run {lane}: {line}", flush=True)
    (run_dir / f"pending-{lane}").write_text(key + "\n", encoding="ascii")
    return False


def _recorded_parts(lane, env):
    try:
        return json.loads((verdict_dir(env=env) / f"{lane}.json").read_text(
            encoding="utf-8")).get("parts")
    except (OSError, ValueError, AttributeError):
        return None


def run_key(inv, lane, run_dir):
    """The lane's (key, components), hashed once per inventory per land run.

    The first lane of an inventory hashes it under a lock and leaves the
    result in DIR/key-<inventory>; every later lane sharing it reads that file.
    """
    name = lane_inputs.inventory_name(inv, lane)
    path = run_dir / f"key-{name}"
    with open(run_dir / f".key-{name}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if path.exists():
            parts = json.loads(path.read_text(encoding="ascii"))
        else:
            parts = lane_inputs.key_parts(lane, inv=inv)
            path.write_text(json.dumps(parts) + "\n", encoding="ascii")
        return lane_inputs.combine(parts), parts


def ran(lane, run_dir):
    pending = run_dir / f"pending-{lane}"
    if pending.exists():
        _append(run_dir / "ran", f"{lane} {pending.read_text().strip()}")
        pending.unlink()


def commit(inv, run_dir, tested, env=os.environ):
    count = 0
    path = run_dir / "ran"
    if path.exists():
        # Rehash each inventory once: a lane-time build that changed a keyed
        # file since the run's key was taken drops every verdict of that
        # inventory, so none is recorded for inputs its lanes did not see.
        now = {}
        for line in path.read_text().splitlines():
            lane, key = line.split()
            name = lane_inputs.inventory_name(inv, lane)
            if name not in now:
                now[name] = lane_inputs.key_parts(lane, inv=inv)
            if lane_inputs.combine(now[name]) != key:
                # Name the components (#1861: the bare line hid that only
                # the artifacts had moved, built by a lane recipe).
                try:
                    taken = json.loads((run_dir / f"key-{name}").read_text(encoding="ascii"))
                except (OSError, ValueError):
                    taken = None
                moved = ", ".join(lane_inputs.changed(taken, now[name]))
                print(f"lane-cache: not recording {lane}: its inputs changed during the run"
                      f" ({moved})", flush=True)
                continue
            if record(inv, lane, key, tested, env=env, parts=now[name]):
                count += 1
    print(f"lane-cache: recorded {count} green verdict(s) for {tested}")


def reused(run_dir):
    path = run_dir / "reused"
    return [line.split()[0] for line in path.read_text().splitlines()] if path.exists() else []


def main(argv, env=os.environ):
    inv = lane_inputs.load()
    run_dir = Path(env.get("TAKIBI_LANE_CACHE_DIR", "."))
    tested = env.get("TAKIBI_LANE_CACHE_TESTED", "")
    if len(argv) == 2 and argv[0] == "begin":
        try:
            return 0 if begin(inv, argv[1], run_dir, tested, env) else 1
        except Exception as error:  # Any doubt runs the lane.
            print(f"lane-cache: run {argv[1]}: {error}", flush=True)
            return 1
    if len(argv) == 2 and argv[0] == "ran":
        ran(argv[1], run_dir)
        return 0
    if argv == ["commit"]:
        commit(inv, run_dir, tested, env)
        return 0
    if argv == ["full-run"]:
        return 0 if not reused(run_dir) else 1
    if argv == ["report"]:
        for lane in reused(run_dir):
            print(lane)
        return 0
    if len(argv) == 4 and argv[0] == "lookup":
        ok, line = lookup(inv, argv[1], argv[2], argv[3], env=env)
        print(line if ok else f"lane-cache: run {argv[1]}: {line}")
        return 0 if ok else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
