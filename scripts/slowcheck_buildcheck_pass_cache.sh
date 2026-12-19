#!/usr/bin/env bash
# Controls for the buildcheck pass cache (GitHub issue #1854, step 2,
# scripts/buildcheck_pass_cache.py). A planted tree holds a copy of the real
# script, a kernel/ tree with a generated file, and a fake compiler; a
# counted check stands in for a buildcheck. Proves: a second run with
# byte-identical inputs reuses; a one-byte change to a tracked source, a
# generated kernel/build file, a scripts/ file, the compiler or the compile
# flags runs the check again (stale reuse impossible); a failing check
# records nothing; a tree changed during the run records nothing; and with
# TAKIBI_PASS_CACHE unset or TAKIBI_LAND_ALLCHECK set nothing is reused.
# Also that the Makefile wires it: a worker make exports TAKIBI_PASS_CACHE=1
# and allcheck/cicheck turn it off.
set -euo pipefail
unset TAKIBI_PASS_CACHE TAKIBI_PASS_CACHE_DIR TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR MAKELEVEL MAKEFLAGS
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -r "$tmp"' EXIT
fail() { echo "FAIL buildcheck-pass-cache: $*" >&2; exit 1; }
cases=0

t="$tmp/tree"
mkdir -p "$t/scripts" "$t/kernel/mm" "$t/kernel/build/user" "$t/bin"
cp "$repo_root/scripts/buildcheck_pass_cache.py" "$t/scripts/"
echo 'fn a() {}' > "$t/kernel/mm/a.tkb"
echo 'generated' > "$t/kernel/build/user/ext2.tkz"
printf '#!/bin/sh\nexit 0\n' > "$t/bin/compiler"; chmod +x "$t/bin/compiler"
cat > "$t/check.sh" <<'EOF'
#!/bin/sh
echo run >> "$COUNT"
[ -z "${MUTATE:-}" ] || echo x >> "$MUTATE"
"$1" || exit 1
[ -z "${FAILCHECK:-}" ] || exit 3
echo "PASS fake-check"
EOF
export COUNT="$tmp/count" TAKIBI_PASS_CACHE_DIR="$tmp/cache" TAKIBI_KERNEL_COMPILE_FLAGS="--target q"
run() { python3 "$t/scripts/buildcheck_pass_cache.py" fake -- sh "$t/check.sh" "$t/bin/compiler"; }
runs() { [ -f "$COUNT" ] && wc -l < "$COUNT" | tr -d ' ' || echo 0; }
expect() { # expect RUNS-AFTER DESCRIPTION OUTPUT
    [ "$(runs)" = "$1" ] || fail "$2: check ran $(runs) times, expected $1"
    cases=$((cases + 1))
}

export TAKIBI_PASS_CACHE=1
out=$(run); expect 1 "first run"
echo "$out" | grep -q 'PASS fake-check' || fail "first run output: $out"
out=$(run); expect 1 "identical inputs"
echo "$out" | grep -q '^PASS fake-check' || fail "reuse did not replay the PASS line: $out"
echo "$out" | grep -q '^REUSED fake:' || fail "reuse not named: $out"

echo 'fn b() {}' >> "$t/kernel/mm/a.tkb"; run >/dev/null; expect 2 "edited kernel source"
run >/dev/null; expect 2 "edited kernel source, second run"
echo 'regenerated' > "$t/kernel/build/user/ext2.tkz"; out=$(run); expect 3 "edited generated kernel/build file"
echo "$out" | grep -q '1 input(s) differ from the newest receipt.*file:kernel/build/user/ext2.tkz' || fail "a miss did not name the changed file: $out"
echo '# c' >> "$t/scripts/buildcheck_pass_cache.py"; run >/dev/null; expect 4 "edited scripts/ file"
printf '#!/bin/sh\nexit 0 \n' > "$t/bin/compiler"; run >/dev/null; expect 5 "edited compiler binary"
TAKIBI_KERNEL_COMPILE_FLAGS="--target r" run >/dev/null; expect 6 "changed compile flags"
chmod -x "$t/kernel/mm/a.tkb"; chmod +x "$t/kernel/mm/a.tkb"; run >/dev/null; expect 7 "executable bit flipped"
run >/dev/null; expect 7 "unchanged after mode flip"

echo 'fn c() {}' >> "$t/kernel/mm/a.tkb"
status=0; FAILCHECK=1 run >/dev/null || status=$?
[ "$status" = 3 ] || fail "a failing check exited $status, expected 3"
cases=$((cases + 1))
status=0; FAILCHECK=1 run >/dev/null || status=$?
expect 9 "a failure is not recorded"
[ "$status" = 3 ] || fail "a rerun failing check exited $status"

echo 'fn d() {}' >> "$t/kernel/mm/a.tkb"
out=$(MUTATE="$t/kernel/mm/a.tkb" run); expect 10 "tree changed during run"
echo "$out" | grep -q 'inputs changed during the run' || fail "mid-run change not named: $out"
run >/dev/null; expect 11 "nothing recorded for a mid-run change"

TAKIBI_PASS_CACHE= run >/dev/null; expect 12 "cache off"
TAKIBI_LAND_ALLCHECK=1 run >/dev/null; expect 13 "inside a land"
run >/dev/null; expect 13 "the receipt is still reused by a worker"

cd "$repo_root"
probe='zz-1854-cache: ; @printf "%s\n" "$$TAKIBI_PASS_CACHE"'
got=$(make -s --no-print-directory --eval "$probe" zz-1854-cache)
[ "$got" = 1 ] || fail "a worker make exported TAKIBI_PASS_CACHE='$got'"
cases=$((cases + 1))
n=$(grep -c 'export TAKIBI_LANE_TIMING_DIR="$(LANE_TIMING_DIR)" TAKIBI_PASS_CACHE=0;' Makefile)
[ "$n" = 2 ] || fail "allcheck and cicheck must turn the pass cache off ($n recipes do)"
cases=$((cases + 1))
n=$(grep -c "buildcheck_pass_cache.py buildcheck-" Makefile)
[ "$n" = 4 ] || fail "expected the four overlay buildchecks behind the cache, found $n"
cases=$((cases + 1))
echo "PASS buildcheck-pass-cache: $cases cases (identical inputs reuse; source, generated file, script, compiler, flag and mode edits rerun; failures and mid-run changes record nothing; off outside worker makes)"
