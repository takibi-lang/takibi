#!/usr/bin/env bash
# Controls for the worker lane recorder (GitHub issue #1854): a top-level
# make outside an aggregate exports TAKIBI_LANE_TIMING_DIR as the worktree's
# _build/worker-lane-timing; an outer directory (an allcheck's) wins; a land
# wait leaves a land-lock.waits record; and scripts/summarize_worker_lanes.py
# charges that wait to the lane run that contains it. Planted registry and a
# temporary timing directory; no QEMU, no real land.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL MAKELEVEL MAKEFLAGS
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
tmp_dir="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -r "$tmp_dir"' EXIT
fail() { echo "FAIL worker-lane-timing: $*" >&2; exit 1; }
cases=0
probe='zz-1854-probe: ; @printf "%s\n" "$$TAKIBI_LANE_TIMING_DIR"'
got=$(make -s --no-print-directory --eval "$probe" zz-1854-probe)
[ "$got" = "$repo_root/_build/worker-lane-timing" ] || fail "a worker make exported '$got'"
cases=$((cases + 1))
got=$(TAKIBI_LANE_TIMING_DIR=/outer make -s --no-print-directory --eval "$probe" zz-1854-probe)
[ "$got" = /outer ] || fail "an outer timing directory was replaced by '$got'"
cases=$((cases + 1))

# A land wait inside a lane run is recorded and charged to that run.
export TAKIBI_SESSION_REGISTRY="$tmp_dir/registry" TAKIBI_LANE_TIMING_DIR="$tmp_dir/timing"
bash -c ". scripts/vcpu_lease.sh; resource_lease_land_hold planted && : > '$tmp_dir/held' && exec sleep 2" >/dev/null 2>&1 &
for _ in $(seq 50); do [ -e "$tmp_dir/held" ] && break; sleep 0.1; done
[ -e "$tmp_dir/held" ] || fail "the planted land did not take land.lock"
bash scripts/lane_timing.sh begin zz-lane
bash -c ". scripts/vcpu_lease.sh; resource_lease_land_wait zz-lane" 2>/dev/null || fail "the land wait failed"
sleep 0.2
bash scripts/lane_timing.sh end zz-lane 0
grep -q '"lane":"zz-lane"' "$tmp_dir/timing/land-lock.waits" || fail "no land-lock.waits record"
cases=$((cases + 1))
row=$(python3 scripts/summarize_worker_lanes.py --json "$tmp_dir/timing")
python3 - "$row" <<'PY' || fail "the summary did not charge the wait: $row"
import json, sys
r = json.loads(sys.argv[1].splitlines()[0])
assert r['lane'] == 'zz-lane' and r['land_wait'] >= 1.0 and r['run'] < r['wall'], r
PY
cases=$((cases + 1))
# GitHub issue #1879: the receipt itself carries the wait as land_wait, apart
# from CPU; a run with no wait carries 0.
python3 - "$tmp_dir/timing/zz-lane.jsonl" <<'PY' || fail "the receipt has no land_wait: $(cat "$tmp_dir/timing/zz-lane.jsonl")"
import json, sys
r = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert r['land_wait'] >= 1.0 and r['land_wait'] <= r['elapsed'], r
PY
bash scripts/lane_timing.sh begin zz-idle
bash scripts/lane_timing.sh end zz-idle 0
grep -q '"land_wait":0.000' "$tmp_dir/timing/zz-idle.jsonl" || fail "an unwaited receipt: $(cat "$tmp_dir/timing/zz-idle.jsonl")"
cases=$((cases + 1))
# slowcheck's own land wait sits between its begin and end, so it is charged.
recipe=$(awk '/^slowcheck:/{on=1;next} on&&/^[^\t]/{exit} on' Makefile)
b=$(printf '%s\n' "$recipe" | grep -n 'lane_timing.sh begin slowcheck' | cut -d: -f1)
w=$(printf '%s\n' "$recipe" | grep -n 'WORKER_LAND_WAIT' | cut -d: -f1)
e=$(printf '%s\n' "$recipe" | grep -n 'lane_timing.sh end slowcheck' | cut -d: -f1)
[ -n "$b" ] && [ -n "$w" ] && [ -n "$e" ] && [ "$b" -lt "$w" ] && [ "$w" -lt "$e" ] \
    || fail "slowcheck's land wait is outside its receipt (begin ${b:-none}, wait ${w:-none}, end ${e:-none})"
cases=$((cases + 1))
echo "PASS worker-lane-timing: $cases cases (worker make exports its receipt directory, an outer one wins, a land wait is recorded and charged to its lane run and receipt, slowcheck's wait is inside its receipt)"
