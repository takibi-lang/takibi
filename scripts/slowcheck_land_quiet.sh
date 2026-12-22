#!/usr/bin/env bash
# Controls for how long and through which land phases a worker waits (GitHub
# issue #2006). A hardware.lock land ran 3374 s, 38 minutes of it a
# single-threaded simulator, and every worker lane that waited for it went
# red at the 2700 s lease limit. Planted registry, planted lands and second-
# scale limits only; the default limit is read, never waited for.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL
unset TAKIBI_LAND_WAIT_TIMEOUT TAKIBI_RESOURCE_LEASE_TIMEOUT
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
land=""
trap 'kill $(jobs -p) 2>/dev/null || true; cat "$tmp_dir/child" 2>/dev/null | xargs -r kill 2>/dev/null || true; rm -r "$tmp_dir"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp_dir/registry" TAKIBI_QEMU_VCPU_BUDGET=4 RESOURCE_LEASE_LAND_POLL_SECONDS=1
worker_root="$tmp_dir/x/.claude/worktrees/w"
mkdir -p "$TAKIBI_SESSION_REGISTRY/leases" "$worker_root"
git init -q "$worker_root"
cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL land-quiet: $*" >&2; exit 1; }
lease() { (cd "$worker_root" && bash -c ". '$repo_root/scripts/vcpu_lease.sh'; $1"); }
await() {
    # await FILE WHAT
    local _
    for _ in $(seq 300); do [ -e "$1" ] && return 0; sleep 0.1; done
    fail "$2 did not happen within 30 s"
}
plant_land() {
    # plant_land SCRIPT -- a land that runs SCRIPT once it holds land.lock.
    rm -f "$tmp_dir"/land.*
    TAKIBI_SESSION=planted-land bash -c \
        ". '$repo_root/scripts/vcpu_lease.sh'; resource_lease_land_hold abc123; : > '$tmp_dir/land.held'; $1" \
        >"$tmp_dir/land-out" 2>&1 &
    land=$!
    await "$tmp_dir/land.held" "the planted land's hold"
}

# 1. A land that outlasts the lease limit (1 s here, 2700 s for real) does
# not turn a waiting worker red; the wait has its own, longer limit.
plant_land "exec sleep 3"
TAKIBI_RESOURCE_LEASE_TIMEOUT=1 TAKIBI_LAND_WAIT_TIMEOUT=30 \
    lease "resource_lease_vcpu_acquire 1 lane" 2>"$tmp_dir/long" \
    || fail "a worker went red because the land outlasted the lease limit: $(cat "$tmp_dir/long")"
grep -q "land's allcheck finished" "$tmp_dir/long" || fail "the worker did not wait: $(cat "$tmp_dir/long")"
wait "$land"
claim

# 2. The default limit clears the longest land route seen (3508 s, 31 logs
# of 2026-12-22) and is still a number.
limit="$(lease 'echo "$RESOURCE_LEASE_LAND_TIMEOUT_SECONDS"')"
case "$limit" in ''|*[!0-9]*) fail "the land wait has no numeric limit: '$limit'" ;; esac
[ "$limit" -gt 3508 ] || fail "the default land wait of ${limit}s is shorter than a 3508 s land"
claim

# 3. The wait is bounded, and its failure names the holder.
plant_land "sleep 60 & echo \$! > '$tmp_dir/child'; \
    await() { until [ -e \"\$1\" ]; do sleep 0.1; done; }; \
    await '$tmp_dir/land.go1'; resource_lease_land_quiet_release simulator; \
    sleep 60 & echo \$! >> '$tmp_dir/child'; : > '$tmp_dir/land.loud'; \
    await '$tmp_dir/land.go2'; resource_lease_land_quiet_keep; : > '$tmp_dir/land.quiet'; \
    exec sleep 60"
if TAKIBI_LAND_WAIT_TIMEOUT=1 lease "resource_lease_vcpu_acquire 1 lane" 2>"$tmp_dir/bound"; then
    fail "a worker started beside a land that keeps the host quiet"
fi
grep -q "FAIL resource-lease: a land's allcheck still ran after 1s: planted-land running land allcheck abc123" \
    "$tmp_dir/bound" || fail "the expired wait does not name the land: $(cat "$tmp_dir/bound")"
claim

# 4. A worker already waiting starts when the land releases the host, and a
# later one starts at once; both say whose land runs on.
TAKIBI_LAND_WAIT_TIMEOUT=30 lease "resource_lease_worker_land_wait slowcheck" 2>"$tmp_dir/waiter" &
waiter=$!
until grep -q "waiting for a land" "$tmp_dir/waiter" 2>/dev/null; do sleep 0.1; done
: > "$tmp_dir/land.go1"
await "$tmp_dir/land.loud" "the release"
wait "$waiter" || fail "a waiting worker did not start at the release: $(cat "$tmp_dir/waiter")"
grep -q "released the host; starting slowcheck" "$tmp_dir/waiter" || fail "no release line: $(cat "$tmp_dir/waiter")"
TAKIBI_LAND_WAIT_TIMEOUT=0 lease "resource_lease_vcpu_acquire 1 lane" 2>"$tmp_dir/beside" \
    || fail "a QEMU lane waited although the land released the host: $(cat "$tmp_dir/beside")"
grep -q "beside a land that released the host: planted-land running" "$tmp_dir/beside" \
    || fail "the lane does not say whose land it runs beside: $(cat "$tmp_dir/beside")"
claim

# 5. The release is for load only: a target that shares the takibi-hardware
# checkout or a board, or one nobody classified, still waits, and so does
# the suite lease.
for target in hardware-linux-sim fpga-hw-ci fb-contract-check some-new-target; do
    if TAKIBI_LAND_WAIT_TIMEOUT=0 lease "resource_lease_worker_land_wait $target" 2>/dev/null; then
        fail "$target started beside a land that only released the host's load"
    fi
done
if TAKIBI_LAND_WAIT_TIMEOUT=1 lease "resource_lease_acquire suite worker-suite" 2>"$tmp_dir/suite"; then
    fail "a worker took the suite lease during a land"
fi
grep -q "a land still ran after 1s: planted-land running" "$tmp_dir/suite" \
    || fail "the suite wait does not name the land: $(cat "$tmp_dir/suite")"
claim

# 6. The release never admits a second land.
if TAKIBI_LAND_WAIT_TIMEOUT=1 lease "resource_lease_land_hold second" 2>/dev/null; then
    fail "a second land took land.lock while the first had released the host"
fi
claim

# 7. The next quiet phase holds workers off again, although a child of the
# released phase is still alive with the release's descriptor.
: > "$tmp_dir/land.go2"
await "$tmp_dir/land.quiet" "the next quiet phase"
kill -0 "$(tail -n 1 "$tmp_dir/child")" || fail "the released phase's child is gone; the case tests nothing"
if TAKIBI_LAND_WAIT_TIMEOUT=0 lease "resource_lease_vcpu_acquire 1 lane" 2>/dev/null; then
    fail "a worker started in a quiet phase after a released one"
fi
claim
echo "PASS land-quiet: $cases cases (a land longer than the lease limit is waited out, the wait is bounded and names the land, a released phase starts load-only waiters and nothing else, never a second land, and the next quiet phase holds workers again)"
