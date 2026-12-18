#!/usr/bin/env bash
# Controls for the worker vCPU cap (GitHub issue #1852). With a budget of 8
# and a cap of 4, worker runners together hold at most 4 slots, a land's
# runner still gets the slots above the cap, a land's ticket sorts before a
# worker's, and the cap never drops below the largest guest (4). Planted
# registry only; no QEMU runs.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -r "$tmp_dir"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp_dir/registry" TAKIBI_QEMU_VCPU_BUDGET=8 TAKIBI_QEMU_WORKER_VCPU_CAP=4

cases=0
fail() { echo "FAIL vcpu-worker-cap: $*" >&2; exit 1; }
lease() { bash -c '. "$1/scripts/vcpu_lease.sh"; shift; eval "$*"' lease "$repo_root" "$@"; }

[ "$(lease resource_lease_vcpu_worker_cap)" = 4 ] || fail "cap is not the configured 4"
[ "$(TAKIBI_QEMU_WORKER_VCPU_CAP=1 lease resource_lease_vcpu_worker_cap)" = 4 ] || fail "cap below the largest guest"
[ "$(TAKIBI_QEMU_VCPU_BUDGET=24 TAKIBI_QEMU_WORKER_VCPU_CAP= lease resource_lease_vcpu_worker_cap)" = 12 ] || fail "default is not half the budget"
[ "$(TAKIBI_QEMU_VCPU_BUDGET=2 lease resource_lease_vcpu_worker_cap)" = 2 ] || fail "cap above the budget"
cases=$((cases + 4))

# A worker holds the whole cap; a second worker cannot get one more slot.
lease "resource_lease_vcpu_acquire 4 worker-a && : > '$tmp_dir/a.held' && exec sleep 30" >/dev/null 2>&1 &
for _ in $(seq 100); do [ -e "$tmp_dir/a.held" ] && break; sleep 0.1; done
[ -e "$tmp_dir/a.held" ] || fail "the first worker did not get the cap"
if timeout 3 bash -c '. "$1/scripts/vcpu_lease.sh"; resource_lease_vcpu_acquire 1 worker-b' lease "$repo_root" 2>/dev/null; then fail "a worker got a slot above the cap"; fi
cases=$((cases + 1))
# A land's runner gets the four slots above the cap at once.
TAKIBI_LAND_ALLCHECK=1 lease "resource_lease_vcpu_acquire 4 land-lane" 2>/dev/null \
    || fail "a land runner did not get the slots above the worker cap"
cases=$((cases + 1))
# A land's ticket sorts before an earlier worker's.
w=$(lease "resource_lease_vcpu_ticket_key 1000.000")
l=$(TAKIBI_LAND_ALLCHECK=1 lease "resource_lease_vcpu_ticket_key 2000.000")
[ "$(printf '%s\n%s\n' "$w" "$l" | LC_ALL=C sort | head -n 1)" = "$l" ] || fail "a land ticket sorts after a worker's"
cases=$((cases + 1))
[ "$cases" -gt 0 ] || fail "no case ran"
echo "PASS vcpu-worker-cap: $cases cases (worker slots capped below the budget, land runners above it and first in the queue)"
