#!/usr/bin/env python3
"""Controls for scripts/lane_cache.py (GitHub issue #1555).

In a scratch repository with a commit chain A <- B and an unrelated commit C:

  - a green verdict of A with the same key is reused when testing B, and the
    reuse line names the key and the source commit;
  - a stale key, a verdict naming C (not an ancestor), a malformed commit, a
    red verdict and a verdict of another lane are each refused (forged or
    stale verdicts cannot be reused);
  - TAKIBI_LAND_FULL=1 refuses every reuse;
  - a hardware lane is refused and cannot be recorded even when someone puts
    it on the allowlist; a lane off the allowlist, or without a traced
    witness, is refused.

On land.sh: --keep-green (the lane-budget baseline) runs only under the
`full-run` guard, so a run that reused lanes cannot lower it.

And on the real inventory: every allowlisted lane is a QEMU lane target in
the Makefile and none names a board.

Exit code only (0 = pass, 1 = fail).
"""

import contextlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_cache  # noqa: E402
from pass_line import report_pass  # noqa: E402

# GitHub issue #1389: it reads land.sh, so it clears the land's variables.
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
    return subprocess.run(["git", "-c", "user.name=c", "-c", "user.email=c@c",
                           *args], cwd=repo, check=True, capture_output=True,
                          text=True).stdout.strip()


def main():
    inv = {"cacheable": ["lane-q", "lane-nowitness", "kernelcheck-rpi5"],
           "lanes": {"lane-q": {"witness": "w"}, "lane-nowitness": {},
                     "kernelcheck-rpi5": {"witness": "w"}, "lane-off": {"witness": "w"}}}
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        git(repo, "init", "-q")
        git(repo, "commit", "-q", "--allow-empty", "-m", "A")
        a = git(repo, "rev-parse", "HEAD")
        git(repo, "commit", "-q", "--allow-empty", "-m", "B")
        b = git(repo, "rev-parse", "HEAD")
        git(repo, "checkout", "-q", "--orphan", "other")
        git(repo, "commit", "-q", "--allow-empty", "-m", "C")
        c = git(repo, "rev-parse", "HEAD")
        env = {}

        def look(lane, key, verdict=None):
            if verdict is not None:
                d = lane_cache.verdict_dir(repo)
                d.mkdir(parents=True, exist_ok=True)
                (d / f"{lane}.json").write_text(json.dumps(verdict))
            return lane_cache.lookup(inv, lane, key, b, repo, env)

        expect("record green", lane_cache.record(inv, "lane-q", "k1", a, repo))
        ok, line = look("lane-q", "k1")
        expect("exact key reuses", ok and "key=k1" in line and a in line)
        expect("stale key refused", not look("lane-q", "k2")[0])
        expect("non-ancestor commit refused",
               not look("lane-q", "k1", {"lane": "lane-q", "key": "k1", "commit": c, "status": "green"})[0])
        expect("malformed commit refused",
               not look("lane-q", "k1", {"lane": "lane-q", "key": "k1", "commit": "HEAD", "status": "green"})[0])
        expect("red verdict refused",
               not look("lane-q", "k1", {"lane": "lane-q", "key": "k1", "commit": a, "status": "red"})[0])
        expect("other lane's verdict refused",
               not look("lane-q", "k1", {"lane": "lane-x", "key": "k1", "commit": a, "status": "green"})[0])
        look("lane-q", "k1", {"lane": "lane-q", "key": "k1", "commit": a, "status": "green"})
        env["TAKIBI_LAND_FULL"] = "1"
        expect("forced full run refuses", not look("lane-q", "k1")[0])
        env.clear()
        expect("hardware lane refused",
               not look("kernelcheck-rpi5", "k1", {"lane": "kernelcheck-rpi5", "key": "k1", "commit": a, "status": "green"})[0])
        expect("hardware lane not recorded",
               not lane_cache.record(inv, "kernelcheck-rpi5", "k1", a, repo))
        expect("lane off allowlist refused", lane_cache.eligible(inv, "lane-off") is not None)
        expect("lane without witness refused", lane_cache.eligible(inv, "lane-nowitness") is not None)

        # Two lanes sharing one inventory hash it once per run, and commit
        # rehashes it once: a key that moved during the run (a lane-time
        # build into a keyed directory) records none of that inventory.
        shared = {"cacheable": ["lane-a", "lane-b"], "shared": [], "require_witness": False,
                  "qemu_default": {"inputs": [], "tools": []}, "lanes": {}}
        run_dir = repo / "run"
        run_dir.mkdir()
        calls = []
        real_parts = lane_cache.lane_inputs.key_parts
        now_parts = {"scripts": "s1", "artifacts": "a1"}
        k_now = lane_cache.lane_inputs.combine(now_parts)

        def counted(lane, repo=None, inv=None):
            calls.append(lane)
            return dict(now_parts)
        lane_cache.lane_inputs.key_parts = counted
        try:
            first = lane_cache.run_key(shared, "lane-a", run_dir)
            second = lane_cache.run_key(shared, "lane-b", run_dir)
            expect("a shared inventory is hashed once per run",
                   calls == ["lane-a"] and first == second == (k_now, now_parts))
            (run_dir / "ran").write_text(f"lane-a {k_now}\nlane-b k-then\n")
            verdicts = repo / "commit-verdicts"
            calls.clear()
            with contextlib.redirect_stdout(io.StringIO()):
                lane_cache.commit(shared, run_dir, a, {"TAKIBI_LANE_CACHE_VERDICTS": str(verdicts)})
            expect("commit rehashes a shared inventory once", calls == ["lane-a"])
            expect("a key that moved during the run is not recorded",
                   sorted(p.name for p in verdicts.glob("*.json")) == ["lane-a.json"])
            # #1861: the refusal names the components that moved since the
            # run's key was taken (there, only artifacts a lane built).
            name = lane_cache.lane_inputs.inventory_name(shared, "lane-a")
            then_parts = {"scripts": "s1", "artifacts": "a0"}
            (run_dir / f"key-{name}").write_text(json.dumps(then_parts) + "\n")
            moved_run = run_dir / "ran"
            moved_run.write_text(f"lane-a {lane_cache.lane_inputs.combine(then_parts)}\n")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                lane_cache.commit(shared, run_dir, a, {"TAKIBI_LANE_CACHE_VERDICTS": str(repo / "moved")})
            expect("a moved key's refusal names the moved component",
                   "changed during the run (artifacts)" in out.getvalue())
            recorded = json.loads((verdicts / "lane-a.json").read_text())
            expect("a recorded verdict keeps its key components",
                   recorded.get("parts") == now_parts and recorded["key"] == k_now)
            # D41: a miss names exactly the components that moved.
            now_parts["scripts"] = "s2"
            miss_dir = repo / "miss"
            miss_dir.mkdir()
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                lane_cache.begin(shared, "lane-a", miss_dir, a,
                                 {"TAKIBI_LANE_CACHE_VERDICTS": str(verdicts)})
            expect("a miss names the changed component and only it",
                   "key changed: scripts\n" in out.getvalue())
            expect("a verdict without components is reported as unknown",
                   lane_cache.lane_inputs.changed(None, now_parts)[0].startswith("unknown"))
        finally:
            lane_cache.lane_inputs.key_parts = real_parts

    # The lane budget's baseline is replaced only by a run that reused
    # nothing: every --keep-green in land.sh sits under the full-run guard.
    land = (lane_cache.REPO / "scripts" / "land.sh").read_text()
    guarded = re.findall(r"if python3 scripts/lane_cache.py full-run; then\n(?:.*\n){0,3}?.*--keep-green", land)
    expect("land.sh keeps lane receipts only after a full run",
           land.count("--keep-green") == len(guarded) == 1)

    real = json.loads((lane_cache.REPO / "scripts" / "lane_inputs.json").read_text())
    makefile = (lane_cache.REPO / "Makefile").read_text()
    expect("no lane is both cacheable and not_cacheable",
           not set(real.get("cacheable", [])) & set(real.get("not_cacheable", {})))
    for lane in real.get("cacheable", []):
        expect(f"{lane} is a QEMU lane target",
               "qemu" in lane and re.search(rf"^{re.escape(lane)}:", makefile, re.M))
        expect(f"{lane} names no board", not lane_cache.HARDWARE.search(lane))

    if FAILURES:
        for name in FAILURES:
            print(f"FAIL lane-cache-controls: {name}", file=sys.stderr)
        return 1
    report_pass("lane-cache-controls", "stale, forged and hardware verdicts are refused",
                controls=len(CHECKED))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
