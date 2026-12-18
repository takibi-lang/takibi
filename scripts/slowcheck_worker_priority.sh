#!/usr/bin/env bash
# Control (GitHub issue #1852): a land must not slow a worker's
# wall-clock-bounded gates. A worker that ran langcheck under nice 19 and
# ionice idle during a land saw 4 and then 14 fast-gate members exceed their
# 10 s bound (check_defect_ledger.py among them) that pass alone, and this
# branch's own nice-9 hook failed langcheck the same way. So no make renices
# itself for a land: worker work yields only by waiting (land.lock for QEMU
# and heavy targets, the vCPU cap, the suite-lease yield). This control
# plants a held land.lock (in a private registry) and checks
# that a worker make's recipe keeps the caller's nice and I/O class and is
# not delayed.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL MAKELEVEL MAKEFLAGS
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
tmp_dir="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -r "$tmp_dir"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp_dir/registry"
fail() { echo "FAIL worker-priority: $*" >&2; exit 1; }
base_ni=$(ps -o ni= -p $$ | tr -d ' ')
base_io=$(ionice -p $$ 2>/dev/null || echo none)
bash -c ". scripts/vcpu_lease.sh; resource_lease_land_hold planted && : > '$tmp_dir/held' && exec sleep 60" >/dev/null 2>&1 &
for _ in $(seq 50); do [ -e "$tmp_dir/held" ] && break; sleep 0.1; done
[ -e "$tmp_dir/held" ] || fail "the planted land did not take land.lock"
start=$SECONDS
out=$(timeout 60 make -s --no-print-directory --eval 'zz-1852-probe: ; @ps -o ni= -p $$$$; ionice -p $$$$ 2>/dev/null || echo none' zz-1852-probe)
[ $((SECONDS - start)) -lt 30 ] || fail "a worker make waited for the land"
[ "$(head -n 1 <<<"$out" | tr -d ' ')" = "$base_ni" ] || fail "a worker make was reniced during a land: $out (caller $base_ni)"
[ "$(tail -n 1 <<<"$out")" = "$base_io" ] || fail "a worker make changed I/O class during a land: $out (caller $base_io)"
echo "PASS worker-priority: 1 case (during a planted land a worker make keeps nice $base_ni and I/O class '$base_io' and is not delayed)"
