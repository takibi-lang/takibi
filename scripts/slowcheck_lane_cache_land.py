#!/usr/bin/env python3
"""scripts/run_lane.sh with the lane cache, as scripts/land.sh drives it (#1555).

Against a scratch inventory and scratch verdicts (never the clone's own):
  - kernelcheck-rpi5 runs even with a planted green verdict of its own key
    and even when it is put on the allowlist;
  - a reused lane prints its key and source commit, is listed in the run's
    `reused` file, and its command does not run;
  - TAKIBI_LAND_FULL=1 runs the lane;
  - `lane_cache.py commit` records only the lanes that ran;
  - `full-run` is false after a reuse, so land.sh keeps the last full run's
    lane-budget receipts, and true when nothing was reused.

Slow lane: each case spawns run_lane.sh and Python children.
Exit code only (0 = pass, 1 = fail).
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_cache  # noqa: E402
import lane_inputs  # noqa: E402
from pass_line import report_pass  # noqa: E402

# GitHub issue #1389: clear the land's variables for the whole run.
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


def git(repo, *args):
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True,
                          text=True).stdout.strip()


def run_lane_controls():
    """scripts/run_lane.sh as land.sh drives it, against scratch verdicts."""
    repo = lane_cache.REPO
    head = git(repo, "rev-parse", "HEAD")
    inv = {"require_witness": True,
           "cacheable": ["lane-q", "kernelcheck-rpi5"], "shared": [], "outputs": [],
           "lanes": {"lane-q": {"inputs": ["scripts/lane_cache.py"], "witness": "w"},
                     "kernelcheck-rpi5": {"inputs": ["scripts/lane_cache.py"], "witness": "w"}}}
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "inv.json").write_text(json.dumps(inv))
        verdicts, run_dir = tmp / "verdicts", tmp / "run"
        base = {k: v for k, v in os.environ.items()
                if not k.startswith(("TAKIBI_LANE_", "TAKIBI_LAND_"))}
        base.update(TAKIBI_LANE_INPUTS=str(tmp / "inv.json"),
                    TAKIBI_LANE_CACHE_VERDICTS=str(verdicts),
                    TAKIBI_LANE_CACHE_TESTED=head,
                    TAKIBI_LANE_CACHE_DIR=str(run_dir),
                    TAKIBI_LANE_ARTIFACT_ROOT=str(tmp / "artifacts"))
        key = lane_inputs.key("lane-q", inv=inv)

        def run(lane, extra=None):
            for path in run_dir.glob("*"):
                path.unlink()
            run_dir.mkdir(exist_ok=True)
            marker = tmp / f"ran-{lane}"
            marker.unlink(missing_ok=True)
            env = dict(base, **(extra or {}))
            out = subprocess.run(["bash", str(repo / "scripts" / "run_lane.sh"), lane,
                                  "touch", str(marker)], env=env, capture_output=True,
                                 text=True)
            return out.returncode, out.stdout, marker.exists()

        def full_run():
            return subprocess.run([sys.executable, str(repo / "scripts" / "lane_cache.py"),
                                   "full-run"], env=base, capture_output=True).returncode

        # Plant green verdicts with the right key for both lanes; rpi5's is
        # written by hand because record() refuses it.
        verdicts.mkdir()
        for lane in ("lane-q", "kernelcheck-rpi5"):
            (verdicts / f"{lane}.json").write_text(json.dumps(
                {"lane": lane, "key": lane_inputs.key(lane, inv=inv), "commit": head,
                 "status": "green"}))
        status, out, ran = run("kernelcheck-rpi5")
        expect("rpi5 always runs under land", status == 0 and ran and "reuse" not in out)
        status, out, ran = run("lane-q")
        reused_file = run_dir / "reused"
        expect("reused lane is reported and not run",
               status == 0 and not ran and f"lane-cache: reuse lane-q key={key} from {head}" in out
               and reused_file.exists() and reused_file.read_text().split()[0] == "lane-q")
        expect("a run that reused is not a full run (budget baseline kept)", full_run() == 1)
        status, out, ran = run("lane-q", {"TAKIBI_LAND_FULL": "1"})
        expect("FULL=1 runs the lane", status == 0 and ran and "reuse" not in out)
        expect("a run that reused nothing is a full run", full_run() == 0)
        ran_file = run_dir / "ran"
        expect("a run lane is queued for recording",
               ran_file.exists() and ran_file.read_text().split() == ["lane-q", key])
        # commit records only the lanes in ran (lane-q), never the rpi5 lane.
        (verdicts / "lane-q.json").unlink()
        (verdicts / "kernelcheck-rpi5.json").unlink()
        subprocess.run([sys.executable, str(repo / "scripts" / "lane_cache.py"), "commit"],
                       env=base, check=True, capture_output=True)
        expect("commit records the lanes that ran",
               sorted(p.name for p in verdicts.glob("*.json")) == ["lane-q.json"])


def main():
    run_lane_controls()
    if FAILURES:
        for name in FAILURES:
            print(f"FAIL lane-cache-land: {name}", file=sys.stderr)
        return 1
    report_pass("lane-cache-land", "run_lane.sh reuses, reports and refuses as land.sh needs",
                controls=len(CHECKED))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
