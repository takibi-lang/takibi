#!/usr/bin/env bash
# Controls for worker lane selection (GitHub issue #1854 step 3,
# scripts/worker_lane_select.py). A planted git repository holds a copy of
# the script; each case commits one change on a branch and checks the
# selection: a kernel/, Makefile, compiler or unknown-path change selects
# every lane; docs only selects langcheck; an unreferenced check_ control
# skips only the kernel lanes; a check_ module another script imports keeps
# them; TAKIBI_LAND_ALLCHECK selects every lane; each selection is recorded;
# and `misses` counts a red land whose failing lane the worker skipped.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_SELECT_BASE TAKIBI_SELECT_RECORD
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -r "$tmp"' EXIT
fail() { echo "FAIL worker-lane-select: $*" >&2; exit 1; }
cases=0
all="langcheck linuxcheck test allcheck-prebuild slowcheck kernelcheck-qemu-main"
r="$tmp/repo"
mkdir -p "$r/scripts" "$r/kernel" "$r/docs" "$r/lib"
cp "$repo_root/scripts/worker_lane_select.py" "$r/scripts/"
echo 'x:' > "$r/Makefile"; echo a > "$r/kernel/a.tkb"; echo d > "$r/docs/d.md"
echo l > "$r/lib/l.ml"; echo 'import check_mod' > "$r/scripts/buildcheck_user.py"
echo m > "$r/scripts/check_mod.py"; echo c > "$r/scripts/check_lonely.py"
git -C "$r" init -q -b main
git -C "$r" -c user.name=t -c user.email=t@t add -A
git -C "$r" -c user.name=t -c user.email=t@t commit -qm base
export TAKIBI_SELECT_BASE=main TAKIBI_SELECT_RECORD="$tmp/selections.jsonl"
sel() { python3 "$r/scripts/worker_lane_select.py" select 2>"$tmp/err"; }
case_for() { # case_for NAME FILE EXPECTED
    git -C "$r" checkout -q main; git -C "$r" checkout -q -B "case-$1"
    echo "edit $1" >> "$r/$2"
    git -C "$r" -c user.name=t -c user.email=t@t commit -qam "case $1"
    got=$(sel)
    [ "$got" = "$3" ] || fail "$1 ($2) selected '$got', expected '$3'"
    cases=$((cases + 1))
}
case_for kernel kernel/a.tkb "$all"
grep -q skip "$tmp/err" && fail "a kernel change skipped a lane: $(cat "$tmp/err")"
case_for makefile Makefile "$all"
case_for compiler lib/l.ml "$all"
case_for docs docs/d.md "langcheck"
grep -q '^worker-gates: skip kernelcheck-qemu-main: only documentation changed' "$tmp/err" || fail "skip reason not printed: $(cat "$tmp/err")"
case_for lonely scripts/check_lonely.py "langcheck linuxcheck test slowcheck"
case_for imported scripts/check_mod.py "$all"
case_for buildcheck scripts/buildcheck_user.py "$all"
# Uncommitted kernel edit on a docs-only branch still selects everything.
git -C "$r" checkout -q case-docs; echo dirty >> "$r/kernel/a.tkb"
[ "$(sel)" = "$all" ] || fail "an uncommitted kernel edit did not select every lane"
git -C "$r" checkout -q -- kernel/a.tkb
cases=$((cases + 1))
[ "$(TAKIBI_LAND_ALLCHECK=1 sel)" = "$all" ] || fail "a land selected fewer than every lane"
cases=$((cases + 1))
[ "$(TAKIBI_SELECT_BASE=nosuch sel)" = "$all" ] || fail "an uncomputable diff did not select every lane"
cases=$((cases + 1))
n=$(wc -l < "$tmp/selections.jsonl")
[ "$n" -ge 10 ] || fail "only $n selections recorded"
cases=$((cases + 1))

# Miss counter: a red land carrying the lonely branch's commit that failed
# kernelcheck-qemu-main is a miss; one that failed only langcheck is not.
git -C "$r" checkout -q case-lonely; sel >/dev/null
sha=$(git -C "$r" rev-parse HEAD)
mkdir -p "$tmp/land"
printf 'FAIL kernelcheck-qemu-main: boot\nland: phase exit 1 at x (+1s)\n' > "$tmp/land/allcheck-$sha-1.log"
out=$(python3 "$r/scripts/worker_lane_select.py" misses "$tmp/land")
grep -q "^MISS ${sha:0:12}" <<< "$out" || fail "the miss was not counted: $out"
cases=$((cases + 1))
printf 'FAIL langcheck: x\nland: phase exit 1 at x (+1s)\n' > "$tmp/land/allcheck-$sha-1.log"
out=$(python3 "$r/scripts/worker_lane_select.py" misses "$tmp/land")
grep -q '^MISS' <<< "$out" && fail "a red in a selected lane counted as a miss: $out"
cases=$((cases + 1))
cd "$repo_root"
grep -q 'python3 scripts/worker_lane_select.py select' Makefile || fail "worker-gates does not select through the script"
cases=$((cases + 1))
echo "PASS worker-lane-select: $cases cases (kernel, Makefile, compiler, imported-script and uncommitted changes select every lane; docs and lone controls skip with a printed reason; land and unknown diff select all; selections recorded; misses counted)"
