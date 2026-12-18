#!/usr/bin/env bash
# Control for the worker priority (GitHub issue #1852): a top-level make
# outside a land runs its recipes at nice 9 (or the caller's nice when that
# is already lower priority) and I/O class idle; under scripts/land.sh
# (TAKIBI_LAND_PRIORITY=1) they keep the caller's priority.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL TAKIBI_LAND_PRIORITY MAKELEVEL MAKEFLAGS
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
fail() { echo "FAIL worker-priority: $*" >&2; exit 1; }
base=$(ps -o ni= -p $$ | tr -d ' ')
probe() { make -s --no-print-directory --eval 'zz-1852-probe: ; @ps -o ni= -p $$$$; ionice -p $$$$' zz-1852-probe; }
# A private pattern, so the planted land below is not seen as a land by
# other sessions' waits on this host.
export TAKIBI_LAND_PGREP="[t]akibi-1852-planted-land-$$"
# With no land running, a worker make keeps the caller's priority.
if :; then
    out=$(probe)
    [ "$(head -n 1 <<<"$out" | tr -d ' ')" = "$base" ] || fail "a worker make was reniced with no land running: $out"
    grep -q '^idle' <<<"$out" && fail "a worker make is I/O idle with no land running: $out"
fi
# A planted land (a process matching the pattern).
bash -c "exec -a takibi-1852-planted-land-$$ sleep 60" >/dev/null 2>&1 &
planted=$!
trap 'kill "$planted" 2>/dev/null || true' EXIT
sleep 0.3
out=$(probe)
want=$(( base > 9 ? base : 9 ))
[ "$(printf '%s\n' "$out" | head -n 1 | tr -d ' ')" = "$want" ] || fail "worker recipe nice is not $want: $out"
grep -q "^idle" <<<"$out" || fail "worker recipe I/O class is not idle: $out"
out=$(TAKIBI_LAND_PRIORITY=1 probe)
[ "$(printf '%s\n' "$out" | head -n 1 | tr -d ' ')" = "$base" ] || fail "a land's recipe was reniced: $out"
grep -q "^idle" <<<"$out" && fail "a land's recipe is I/O idle: $out"
echo "PASS worker-priority: 3 cases (no land: caller priority; under a land: worker recipes at nice $want and I/O idle; the land's own at nice $base, default I/O)"
