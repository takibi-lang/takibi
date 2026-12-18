#!/usr/bin/env bash
# Controls for the suite-lease yield (GitHub issue #1852): a worker process
# (a root under .claude/worktrees/, outside a land) does not hold the suite
# lease while a land waits for it. Planted registry and planted roots only.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -r "$tmp_dir"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp_dir/registry" RESOURCE_LEASE_YIELD_POLL_SECONDS=1
mkdir -p "$TAKIBI_SESSION_REGISTRY/leases"
worker_root="$tmp_dir/x/.claude/worktrees/w"
cases=0
fail() { echo "FAIL suite-yield: $*" >&2; exit 1; }
suite_free() { (exec 9>"$TAKIBI_SESSION_REGISTRY/leases/suite.lock" && flock -n 9); }

# 1. A worker holding the suite lease is ended once a land holds land.lock.
TAKIBI_SUITE_ROOT="$worker_root" setsid bash -c \
    ". '$repo_root/scripts/vcpu_lease.sh'; resource_lease_acquire suite worker-repro && : > '$tmp_dir/held' && sleep 60" \
    >/dev/null 2>"$tmp_dir/worker.err" &
worker=$!
for _ in $(seq 50); do [ -e "$tmp_dir/held" ] && break; sleep 0.1; done
[ -e "$tmp_dir/held" ] || fail "the worker did not take the suite lease"
suite_free && fail "the suite lease is free while the worker holds it"
bash -c ". '$repo_root/scripts/vcpu_lease.sh'; resource_lease_land_hold planted && : > '$tmp_dir/land' && sleep 30" >/dev/null 2>&1 &
for _ in $(seq 100); do suite_free && break; sleep 0.1; done
suite_free || fail "the worker still held the suite lease 10 s into a land"
grep -q 'yielded the suite lease to a land' "$tmp_dir/worker.err" || fail "no yield line: $(cat "$tmp_dir/worker.err")"
kill -0 "$worker" 2>/dev/null && fail "the worker process survived its yield"
cases=$((cases + 1))

# 2. While the land holds land.lock, a worker waits before taking the lease.
if TAKIBI_SUITE_ROOT="$worker_root" timeout 3 bash -c \
        ". '$repo_root/scripts/vcpu_lease.sh'; resource_lease_acquire suite worker-late" 2>/dev/null; then
    fail "a worker took the suite lease during a land"
fi
cases=$((cases + 1))

# 3. Outside a worker worktree (the coordinator's checkout) nothing waits.
TAKIBI_SUITE_ROOT="$tmp_dir/main" timeout 3 bash -c \
    ". '$repo_root/scripts/vcpu_lease.sh'; resource_lease_acquire suite main-checkout" \
    || fail "a non-worker suite run waited for the land"
cases=$((cases + 1))
echo "PASS suite-yield: $cases cases (a worker suite holder yields to a land, a worker waits for one, the coordinator's checkout does not)"
