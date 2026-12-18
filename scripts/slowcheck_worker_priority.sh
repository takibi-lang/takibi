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
out=$(probe)
want=$(( base > 9 ? base : 9 ))
[ "$(printf '%s\n' "$out" | head -n 1 | tr -d ' ')" = "$want" ] || fail "worker recipe nice is not $want: $out"
printf '%s\n' "$out" | grep -q '^idle' || fail "worker recipe I/O class is not idle: $out"
out=$(TAKIBI_LAND_PRIORITY=1 probe)
[ "$(printf '%s\n' "$out" | head -n 1 | tr -d ' ')" = "$base" ] || fail "a land's recipe was reniced: $out"
printf '%s\n' "$out" | grep -q '^idle' && fail "a land's recipe is I/O idle: $out"
echo "PASS worker-priority: 2 cases (worker recipes at nice $want and I/O idle; a land's at nice $base, default I/O)"
