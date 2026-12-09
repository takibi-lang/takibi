#!/usr/bin/env bash
# Controls for scripts/run_check_lane.sh reporting every failing member
# (GitHub issue #1570). The lane used to stop at its first failure, so one red
# member hid every later one. The control runs a copy of the runner in a
# fabricated tree whose lane has two failing members around passing ones.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL run-check-lane control: $*" >&2; exit 1; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
mkdir "$tmp_dir/scripts"
cp "$repo_root/scripts/run_check_lane.sh" "$tmp_dir/scripts/"
ran="$tmp_dir/ran"
for name in a_pass b_fail c_pass d_fail e_pass; do
    status=0
    case "$name" in *_fail) status=3;; esac
    printf 'echo %s >> "%s"\nexit %s\n' "$name" "$ran" "$status" \
        > "$tmp_dir/scripts/probe_$name.sh"
done

status=0
output="$(bash "$tmp_dir/scripts/run_check_lane.sh" probe 2>&1)" || status=$?

[ "$status" -eq 3 ] && claim \
    || fail "a lane with failing members exited $status, not the first failing status 3: $output"
[ "$(tr '\n' ' ' < "$ran")" = "a_pass b_fail c_pass d_fail e_pass " ] && claim \
    || fail "not every member ran after a failure: $(tr '\n' ' ' < "$ran")"
grep -q "FAIL probe-lane: probe_b_fail.sh exited 3" <<<"$output" && claim \
    || fail "the first failing member was not reported: $output"
grep -q "FAIL probe-lane: probe_d_fail.sh exited 3" <<<"$output" && claim \
    || fail "the second failing member was not reported: $output"
grep -q "FAIL probe-lane: 2 of 5 members failed: probe_b_fail.sh probe_d_fail.sh" <<<"$output" && claim \
    || fail "the summary did not name both failures: $output"
grep -q "PASS probe-lane" <<<"$output" && fail "a red lane printed PASS: $output" || claim

# The green lane still passes, so the control is not red about everything.
rm "$tmp_dir/scripts/probe_b_fail.sh" "$tmp_dir/scripts/probe_d_fail.sh"
output="$(bash "$tmp_dir/scripts/run_check_lane.sh" probe 2>&1)" \
    && claim || fail "a lane of passing members failed: $output"
grep -q "PASS probe-lane: 3 members" <<<"$output" && claim \
    || fail "a green lane did not report its members: $output"

echo "PASS run-check-lane controls: $cases claims -- every member runs after a failure, each failing member and a summary of both are reported, the lane exits with the first failing status, and a green lane still passes"
