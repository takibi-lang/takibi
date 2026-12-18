#!/usr/bin/env bash
# Regression controls for scripts/run_qemu_lanes_under_load.sh's failure
# report (#1862). The runner used to keep only `^FAIL kernel` lines, so a
# failing step's own FAIL line (indented, or naming the step rather than the
# lane) was dropped and the repro could not say which step failed without a
# rerun. The control runs one round against a stub `make` that fails like a
# lane with two failing steps; no QEMU and no CPU burners run.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL qemu-lanes-under-load-controls: $*" >&2; exit 1; }

# A partial tree: the runner resolves its repo root from its own path.
tree="$tmp_dir/tree"
mkdir -p "$tree/scripts" "$tmp_dir/bin" "$tmp_dir/registry"
cp "$repo_root/scripts/run_qemu_lanes_under_load.sh" \
    "$repo_root/scripts/resource_lease.sh" "$tree/scripts/"
cat >"$tmp_dir/bin/make" <<'STUB'
#!/bin/sh
echo "PASS boot"
echo "FAIL tcp-isn-key: second connection reused the first ISN"
echo "  FAIL step virtio-blk: completion wait timed out"
echo "FAIL kernel $1: 2 steps failed"
exit 1
STUB
chmod +x "$tmp_dir/bin/make"

status=0
output="$(env PATH="$tmp_dir/bin:$PATH" \
    TAKIBI_SESSION_REGISTRY="$tmp_dir/registry" \
    bash "$tree/scripts/run_qemu_lanes_under_load.sh" -r 1 -p 0 \
    kernelcheck-qemu-stub 2>&1)" || status=$?
[ "$status" -eq 1 ] && claim || fail "runner exited $status, expected 1: $output"
for wanted in \
    "  FAIL tcp-isn-key: second connection reused the first ISN" \
    "    FAIL step virtio-blk: completion wait timed out" \
    "  FAIL kernel kernelcheck-qemu-stub: 2 steps failed"; do
    grep -qxF -- "$wanted" <<<"$output" && claim ||
        fail "report lacks '$wanted': $output"
done
grep -q "PASS boot" <<<"$output" && fail "report repeats a passing step: $output"
claim

echo "PASS qemu-lanes-under-load-controls: $cases claims"
