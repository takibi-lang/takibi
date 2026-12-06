#!/usr/bin/env bash
# Controls for the one-lane-chain-per-worktree claim (GitHub issue #1433,
# scripts/qemu_lane_owner.sh). Real processes stand in for lane chains, and
# the owner record is a temporary file, so this touches no QEMU and no port.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
pids=()
cleanup() {
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
    rm -r "$tmp_dir"
}
trap cleanup EXIT

cases=0
claim() { cases=$((cases + 1)); }
fail() {
    echo "FAIL qemu-lane-owner: $1" >&2
    exit 1
}

# shellcheck source=scripts/qemu_lane_owner.sh
. "$repo_root/scripts/qemu_lane_owner.sh"
export TAKIBI_QEMU_LANE_OWNER_FILE="$tmp_dir/owner"

chain() { sleep 300 & pids+=("$!"); }

chain; a="${pids[-1]}"
chain; b="${pids[-1]}"

[ ! -e "$TAKIBI_QEMU_LANE_OWNER_FILE" ] || fail "the first claim already has an owner"
qemu_lane_owner_claim "$a" >"$tmp_dir/first-out" 2>"$tmp_dir/first-err" \
    || fail "the first chain was refused"
[ ! -s "$tmp_dir/first-out" ] && [ ! -s "$tmp_dir/first-err" ] \
    || fail "the first claim was noisy: $(cat "$tmp_dir/first-out" "$tmp_dir/first-err")"
expected_owner="$a $(qemu_lane_owner_starttime "$a")"
[ "$(cat "$TAKIBI_QEMU_LANE_OWNER_FILE")" = "$expected_owner" ] \
    || fail "the first claim did not record the owning chain and generation"
claim
qemu_lane_owner_claim "$a" 2>/dev/null || fail "a second lane of the owning chain was refused"
claim
status=0
qemu_lane_owner_claim "$b" 2>"$tmp_dir/err" || status=$?
[ "$status" = 1 ] || fail "the live competing claim exited $status"
grep -q "another QEMU lane chain owns this worktree: pid $a" "$tmp_dir/err" \
    || fail "the refusal does not name the owning chain: $(cat "$tmp_dir/err")"
[ "$(cat "$TAKIBI_QEMU_LANE_OWNER_FILE")" = "$expected_owner" ] \
    || fail "the competing claim replaced the live owner"
claim

# Run the real race lane entry with an inert port preflight. The owning
# chain reaches the stub, which always exits before any guest setup.
runner="$tmp_dir/runner/scripts"
mkdir -p "$runner"
cp "$repo_root/scripts/"{run_kernel_race_window_qemutest.sh,qemu_lane_owner.sh} "$runner/"
echo 'qemu_session_shift_ports() { return 0; }' > "$runner/qemu_session_ports.sh"
cat > "$runner/qemu_port_guard.py" <<'PYTHON'
from pathlib import Path
Path(__file__).with_name("port-preflight").touch()
raise SystemExit(1)
PYTHON

run_race_entry() {
    TAKIBI_LANE_ROOT_PID="$1" \
        KERNEL_QEMU_RACE_WINDOW="owner-control" \
        KERNEL_QEMU_RACE_WINDOW_SIGNATURE=unused \
        KERNEL_QEMU_RACE_WINDOW_ARTIFACT_DIR="$tmp_dir/artifacts" \
        bash "$runner/run_kernel_race_window_qemutest.sh"
}

status=0
run_race_entry "$b" 2>"$tmp_dir/race-err" || status=$?
[ "$status" = 1 ] || fail "the second race chain exited $status"
[ ! -e "$runner/port-preflight" ] && [ ! -e "$tmp_dir/artifacts" ] \
    || fail "the second race chain reached preflight or created an artifact"
grep -q "another QEMU lane chain owns this worktree: pid $a" "$tmp_dir/race-err" \
    || fail "the race runner refusal did not name the live owner"
claim

status=0
run_race_entry "$a" 2>"$tmp_dir/race-err" || status=$?
[ "$status" = 1 ] && [ -f "$runner/port-preflight" ] \
    || fail "the owning race chain did not reach the inert preflight"
[ ! -e "$tmp_dir/artifacts" ] || fail "the inert preflight produced artifacts"
claim

kill "$a"; wait "$a" 2>/dev/null || true
qemu_lane_owner_claim "$b" 2>/dev/null || fail "a dead owner still refused a new chain"
claim

# A record whose PID is live but whose start time differs is a reused PID.
chain; c="${pids[-1]}"
echo "$c 1" > "$TAKIBI_QEMU_LANE_OWNER_FILE"
qemu_lane_owner_claim "$b" 2>/dev/null || fail "a reused PID was taken for a live owner"
claim

# The gate is wired: qemu.sh claims before it starts QEMU, and the Makefile
# names one chain for all its sub-makes.
grep -q '^qemu_lane_owner_claim || exit 1$' "$repo_root/scripts/qemu.sh" \
    || fail "scripts/qemu.sh does not claim the worktree before starting QEMU"
claim
grep -q '^export TAKIBI_LANE_ROOT_PID$' "$repo_root/Makefile" \
    || fail "the Makefile does not export TAKIBI_LANE_ROOT_PID"
claim
root_a="$(make -s -C "$repo_root" -f "$repo_root/Makefile" --eval 'lane-root-probe: ; @echo $(TAKIBI_LANE_ROOT_PID)' lane-root-probe 2>/dev/null)"
root_b="$(TAKIBI_LANE_ROOT_PID=4242 make -s -C "$repo_root" -f "$repo_root/Makefile" --eval 'lane-root-probe: ; @echo $(TAKIBI_LANE_ROOT_PID)' lane-root-probe 2>/dev/null)"
[ -n "$root_a" ] && [ "$root_a" != "$$" ] || fail "the top-level make named no chain of its own: '$root_a'"
[ "$root_b" = 4242 ] || fail "a sub-make did not inherit its chain: '$root_b'"
claim

echo "PASS qemu-lane-owner: $cases claims -- a quiet first claim records the owner, its own parallel lanes are admitted, another refused by name, dead and reused-PID owners released, the race runner claims before port preflight, and the guest and Makefile wiring is intact"
