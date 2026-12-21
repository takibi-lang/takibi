#!/usr/bin/env bash
# Controls for scripts/hardware_publish.sh (GitHub issue #1654), against local
# bare repositories only: never the real takibi-hardware remote. A planted
# takibi tree holds a copy of the script and the lease helpers, so step 4's
# hardware.lock commit lands there; a planted hardware repo's `make ci` is
# `true` or `false` and its toolchain.sh prints nothing.
#
# Refusals: a dirty clone, a clone without hardware.lock's remote, a rev that
# does not fast-forward main, a red make ci, a dirty hardware.lock. Then a
# green run pushes exactly the rev and commits the bump.
#
# The tiers (#1689): the planted takibi tree's Makefile has stand-in SoC
# lanes that print the hardware clone's `lockstep` file, and a stand-in
# hardware-linux-sim and fpga-i9-kernel-smoke; the planted ci writes a
# nextpnr.log from the clone's `fmax` file; `gh` and `dune` are stubs on
# PATH. Refusals: a core diff without its review marker, a lane log without
# a lockstep count, an fmax that falls past the seed slack. A peripheral-only
# diff runs the light tier (no hardware-linux-sim, no review), and a busy
# board lease leaves an owed row in the bump commit.
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL hardware-publish control: $*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$tmp"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp/registry" TAKIBI_RESOURCE_LEASE_TIMEOUT=5
export TAKIBI_HARDWARE_HOME="$tmp/hwhome"
# One stand-in SoC lane: the planted Makefile has only riscv32-bare-soc, and
# the default lane list (with the kernel lanes) would run real targets.
export TAKIBI_PUBLISH_SOC_LANES=riscv32-bare-soc
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home"
mkdir -p "$HOME"
g() { git -c user.name=c -c user.email=c@c -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

# The remote (bare) and an agent's clone of it.
g init -q --bare "$tmp/remote.git"
g clone -q "$tmp/remote.git" "$tmp/seed" 2>/dev/null
mkdir -p "$tmp/seed/scripts"
printf '#!/bin/sh\n' >"$tmp/seed/scripts/toolchain.sh"
chmod +x "$tmp/seed/scripts/toolchain.sh"
hw_makefile() {  # hw_makefile CI_RESULT
  # #1985: make ci records the vCPU lease runner it was given.
  printf 'ci:\n\t%s\n\techo "$$TAKIBI_VCPU_LEASE_RUN" >%s/ci.lease\n\tmkdir -p designs/soc/build\n' "$1" "$tmp"
  printf "\techo \"Info: Max frequency for clock 'clk': \$\$(cat fmax) MHz (PASS at 50.00 MHz)\" >designs/soc/build/nextpnr.log\n"
  printf 'soc-i9-images:\n\ttrue\n'
  # make fmax-seeds: one seed log per seed, each at the clone's `fmax`.
  # Without a `timeout_seed` file, the older layout (no result file); with
  # one, takibi-hardware #59's: seed<n>/result says "routed", and the named
  # seed did not converge ("timeout 3600", nextpnr.timeout.log, #1839).
  printf 'fmax-seeds:\n\tfor s in $(SEEDS); do d=designs/soc/build/seed$$s; mkdir -p $$d; '
  printf 'if [ "$$s" = "$$(cat timeout_seed 2>/dev/null)" ]; then echo partial >$$d/nextpnr.timeout.log; echo "timeout 3600" >$$d/result; else '
  printf "echo \"Info: Max frequency for clock 'clk': \$\$(cat fmax) MHz (PASS at 50.00 MHz)\" >\$\$d/nextpnr.log; "
  printf '[ ! -f timeout_seed ] || echo routed >$$d/result; fi; '
  # With a `pnr_args` file, takibi-hardware's seed<n>/pnr-args (#1692).
  printf '[ ! -f pnr_args ] || cp pnr_args $$d/pnr-args; done\n'
}
hw_makefile true >"$tmp/seed/Makefile"
printf 'designs/soc/build/\n' >"$tmp/seed/.gitignore"
echo 55.00 >"$tmp/seed/fmax"
echo '[sim] 9 cycles (x), 7 instructions in lockstep, 0 interrupts' >"$tmp/seed/lockstep"
# The stand-in riscv-formal matrix (#1919): the clone's formal.sh prints
# run.sh's per-check lines; a planted core bug makes it fail.
printf 'echo "PASS insn_add_ch0"\n' >"$tmp/seed/formal.sh"
g -C "$tmp/seed" add -A
g -C "$tmp/seed" commit -qm base
g -C "$tmp/seed" push -q origin main
base=$(git -C "$tmp/seed" rev-parse HEAD)
g clone -q "$tmp/remote.git" "$tmp/clone"
clone=$tmp/clone

# The planted takibi tree.
tree=$tmp/takibi
mkdir -p "$tree/scripts"
cp "$repo_root/scripts/hardware_publish.sh" "$repo_root/scripts/vcpu_lease.sh" \
   "$repo_root/scripts/resource_lease.sh" "$repo_root/scripts/riscv_tier.py" \
   "$repo_root/scripts/rtl_tiers.tsv" "$repo_root/scripts/pass_line.py" \
   "$repo_root/scripts/fpga_smoke_owed.sh" "$repo_root/scripts/vcpu_lease_run.sh" \
   "$tree/scripts/"
printf '# owed\n' >"$tree/scripts/fpga_smoke_owed.tsv"
printf '%s:\n\t%s\n' \
  riscv32-bare-soc "@cat \$(TAKIBI_HARDWARE_DIR)/lockstep; echo '[sim] OK'" \
  hardware-linux-sim "@echo ran >>$tmp/hls.ran" \
  hardware-formal-rv32 "@echo ran >>$tmp/formal.ran; echo \"\$\$TAKIBI_VCPU_LEASE_RUN\" >$tmp/formal.lease; sh \$(TAKIBI_HARDWARE_DIR)/formal.sh" \
  fpga-i9-kernel-smoke "@echo ran >>$tmp/smoke.ran; sh $tmp/smoke.sh" >"$tree/Makefile"
echo 'exit 0' >"$tmp/smoke.sh"
# Stubs: dune builds nothing; gh prints $tmp/comments as the issue's bodies.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/dune"
printf '#!/bin/sh\ncat %s/comments 2>/dev/null\n' "$tmp" >"$tmp/bin/gh"
chmod +x "$tmp/bin/dune" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"
: >"$tmp/comments"
review() { echo "RTL-REVIEW rev=$1 reviewer=second" >>"$tmp/comments"; }
# The base rev's cached fmax: +10% on the one clock.
mkdir -p "$TAKIBI_HARDWARE_HOME/fmax"
for s in 1 2 3 4 5; do
  echo "designs/soc/build/seed$s/nextpnr.log clk 55.00 50.00"
done >"$TAKIBI_HARDWARE_HOME/fmax/$base.txt"
printf 'URL=%s\nCOMMIT=%s\n' "$tmp/remote.git" "$base" >"$tree/hardware.lock"
printf '_build/\n__pycache__/\n' >"$tree/.gitignore"
g init -q "$tree"
g -C "$tree" add -A
g -C "$tree" commit -qm tree
export GIT_AUTHOR_NAME=c GIT_AUTHOR_EMAIL=c@c GIT_COMMITTER_NAME=c GIT_COMMITTER_EMAIL=c@c
publish() { TAKIBI_PUBLISH_SMOKE=${SMOKE:-0} "$tree/scripts/hardware_publish.sh" --issue 1 "$@"; }
commit_in_clone() {  # commit_in_clone CI_RESULT MESSAGE
  hw_makefile "$1" >"$clone/Makefile"
  g -C "$clone" commit -q --allow-empty -am "$2" >/dev/null
  git -C "$clone" rev-parse HEAD
}
commit_file() {  # commit_file PATH CONTENT MESSAGE
  mkdir -p "$(dirname "$clone/$1")"
  echo "$2" >"$clone/$1"
  g -C "$clone" add -A
  g -C "$clone" commit -q -m "$3" >/dev/null
  git -C "$clone" rev-parse HEAD
}
remote_main() { git -C "$tmp/remote.git" rev-parse main; }
lock_commit() { sed -n 's/^COMMIT=//p' "$tree/hardware.lock"; }
refused() {  # refused NAME PATTERN ARGS...
  local name=$1 pattern=$2 out
  shift 2
  if out=$(publish "$@" 2>&1); then fail "$name was published: $out"; fi
  grep -q "$pattern" <<<"$out" || fail "$name refusal did not say '$pattern': $out"
  [ "$(remote_main)" = "$base" ] || fail "$name moved the remote's main"
  [ "$(lock_commit)" = "$base" ] || fail "$name changed hardware.lock"
  claim
}

green=$(commit_in_clone "pwd >$tmp/ci.dir" green)
review "$green"

# A dirty clone.
echo junk >"$clone/untracked"
refused "a dirty clone" "uncommitted or untracked" "$clone"
rm "$clone/untracked"

# A clone whose remotes do not include hardware.lock's URL.
g -C "$clone" remote set-url origin "$tmp/other.git"
refused "a clone of another remote" "no remote with hardware.lock's URL" "$clone"
g -C "$clone" remote set-url origin "$tmp/remote.git"

# A rev that does not fast-forward main: main moved on in the remote.
g -C "$tmp/seed" commit -q --allow-empty -m elsewhere
g -C "$tmp/seed" push -q origin main
moved=$(git -C "$tmp/seed" rev-parse HEAD)
if out=$(publish "$clone" 2>&1); then fail "a non-fast-forward rev was published: $out"; fi
grep -q "does not fast-forward" <<<"$out" || fail "non-fast-forward refusal: $out"
[ "$(remote_main)" = "$moved" ] || fail "a non-fast-forward rev moved the remote's main"
claim
g -C "$tmp/seed" push -q -f origin "$base:main"

# A red make ci.
red=$(commit_in_clone false red)
refused "a red make ci" "make ci is red" "$clone" "$red"
g -C "$clone" reset -q --hard "$green"

# This repository's hardware.lock with uncommitted changes.
echo "# edit" >>"$tree/hardware.lock"
if out=$(publish "$clone" 2>&1); then fail "a dirty hardware.lock was published: $out"; fi
grep -q "hardware.lock has uncommitted changes" <<<"$out" || fail "dirty lock refusal: $out"
[ "$(remote_main)" = "$base" ] || fail "a dirty hardware.lock moved the remote's main"
claim
g -C "$tree" checkout -q -- hardware.lock

# The ci clone sits outside this repository and every dune project: under
# takibi's _build, takibi-hardware's dune walked up to takibi's dune-project
# and the first real make ci failed (#1654). --no-push runs ci only.
out=$(publish --no-push "$clone" "$green" 2>&1) || fail "--no-push on a green rev failed: $out"
[ "$(remote_main)" = "$base" ] && [ "$(lock_commit)" = "$base" ] ||
  fail "--no-push pushed or bumped"
claim
ci_dir=$(cat "$tmp/ci.dir")
case "$ci_dir/" in
  "$tree"/*|"$repo_root"/*) fail "the ci clone $ci_dir is inside a takibi tree" ;;
  "$TAKIBI_HARDWARE_HOME"/publish/*) claim ;;
  *) fail "the ci clone $ci_dir is not under TAKIBI_HARDWARE_HOME/publish" ;;
esac
d=$(dirname "$ci_dir")
while [ "$d" != / ]; do
  [ ! -e "$d/dune-project" ] || fail "the ci clone $ci_dir is inside the dune project $d"
  d=$(dirname "$d")
done
claim
mkdir -p "$tmp/duneproj"
: >"$tmp/duneproj/dune-project"
TAKIBI_HARDWARE_HOME="$tmp/duneproj/hw" refused "a ci clone inside a dune project" \
  "inside the dune project" "$clone" "$green"

# -- #1689 tiers. The Makefile diff is unlisted, so core.
grep -q '^rtl-tier: core' "$TAKIBI_HARDWARE_HOME/publish/$green/tier.log" ||
  fail "an unlisted path did not take the core tier"
claim
[ -s "$tmp/hls.ran" ] || fail "the core tier did not run hardware-linux-sim"
claim
[ -s "$tmp/formal.ran" ] || fail "the core tier did not run the riscv-formal matrix"
claim
# #1985: make ci and the riscv-formal matrix run with TAKIBI_VCPU_LEASE_RUN
# naming this tree's vcpu_lease_run.sh, so takibi-hardware leases its solvers.
for f in ci formal; do
  [ "$(cat "$tmp/$f.lease")" = "$tree/scripts/vcpu_lease_run.sh" ] ||
    fail "$f ran without TAKIBI_VCPU_LEASE_RUN=$tree/scripts/vcpu_lease_run.sh: '$(cat "$tmp/$f.lease")'"
done
[ -x "$tree/scripts/vcpu_lease_run.sh" ] || fail "the lease runner is not executable"
claim
: >"$tmp/hls.ran"

# A core diff without its review marker.
core=$(commit_file ip/rv32/src/pipe.ml core core)
refused "a core diff without review" "without a second reader's review" "$clone" "$core"
grep -q '^rtl-tier: core' "$TAKIBI_HARDWARE_HOME/publish/$core/tier.log" ||
  fail "a CPU core diff did not take the core tier"
claim
review "$core"
out=$(publish --no-push "$clone" "$core" 2>&1) || fail "a reviewed core diff was refused: $out"
claim

# #1919: a planted core bug that riscv-formal catches, and a formal run that
# proved nothing, are refused.
bug=$(commit_file formal.sh 'echo "PASS insn_add_ch0"; echo "FAIL insn_sub_ch0"; exit 1' bug)
review "$bug"
refused "a core bug riscv-formal catches" "riscv-formal (hardware-formal-rv32) failed" "$clone" "$bug"
g -C "$clone" reset -q --hard "$core"
vacuous=$(commit_file formal.sh 'echo "no checks"' vacuous)
review "$vacuous"
refused "a riscv-formal run without a passing check" "riscv-formal ran no passing check" "$clone" "$vacuous"
g -C "$clone" reset -q --hard "$core"

# A lane log without a lockstep count.
nolock=$(commit_file lockstep '[sim] 9 cycles (x), 0 instructions in lockstep' nolock)
review "$nolock"
refused "a lane without lockstep" "without a lockstep comparison" "$clone" "$nolock"

# An fmax that falls past the seed slack (+10% to +4%), and one within it.
g -C "$clone" reset -q --hard "$core"
slow=$(commit_file fmax 52.00 slow)
review "$slow"
refused "an fmax fall past the slack" "fmax rule broken" "$clone" "$slow"
seed=$(commit_file fmax 54.50 seed)
review "$seed"
out=$(publish --no-push "$clone" "$seed" 2>&1) || fail "a seed-sized fmax fall was refused: $out"
! grep -q "did not converge" <<<"$out" || fail "the older seed layout reported a non-converged seed: $out"
claim

# #1839: takibi-hardware #59's layout. All seeds routed passes silently; a
# seed that timed out is named in the output and the fmax record, and the
# clock it leaves with four of five seeds is refused.
routed=$(commit_file timeout_seed none routed)
review "$routed"
out=$(publish --no-push "$clone" "$routed" 2>&1) || fail "all seeds routed was refused: $out"
! grep -q "did not converge" <<<"$out" || fail "all seeds routed reported a non-converged seed: $out"
claim
stuck=$(commit_file timeout_seed 3 stuck)
review "$stuck"
refused "a seed that did not converge" \
  "seeds that did not converge: designs/soc/build/seed3/result timeout 3600" "$clone" "$stuck"
out=$(publish --no-push "$clone" "$stuck" 2>&1) && fail "a seed that did not converge was published: $out"
grep -q "did not converge at $stuck: designs/soc/build/seed3/result timeout 3600" <<<"$out" ||
  fail "a non-converged seed was not reported: $out"
grep -qx "# not-converged designs/soc/build/seed3/result timeout 3600" \
  "$TAKIBI_HARDWARE_HOME/publish/$stuck/fmax.txt" ||
  fail "the fmax record does not name the non-converged seed: $(cat "$TAKIBI_HARDWARE_HOME/publish/$stuck/fmax.txt")"
claim
g -C "$clone" reset -q --hard "$seed"

# #1692: the record names the rev's pinned OSS CAD Suite and each build's
# nextpnr arguments.
commit_file toolchain/oss-cad-suite.conf OSS_CAD_SUITE_DATE=2026-12-19 suite >/dev/null
tagged=$(commit_file pnr_args '--freq 50 --placer-heap-timingweight 30' tagged)
review "$tagged"
out=$(publish --no-push "$clone" "$tagged" 2>&1) || fail "a tagged rev was refused: $out"
grep -qx "# oss-cad-suite 2026-12-19" "$TAKIBI_HARDWARE_HOME/publish/$tagged/fmax.txt" ||
  fail "the fmax record does not name the suite: $(cat "$TAKIBI_HARDWARE_HOME/publish/$tagged/fmax.txt")"
grep -qx "# pnr-args designs/soc/build --freq 50 --placer-heap-timingweight 30" \
  "$TAKIBI_HARDWARE_HOME/publish/$tagged/fmax.txt" ||
  fail "the fmax record does not name the nextpnr arguments: $(cat "$TAKIBI_HARDWARE_HOME/publish/$tagged/fmax.txt")"
claim

# #1932: like with like. A thin clock (+4.5%) holds against a +5% base
# recorded without suite or arguments (a legacy table, read as the current
# suite and default arguments), and against one with the same record; a
# base built with another suite or other arguments is not compared, so the
# clock is judged as new and is under the goal.
thin=$(commit_file fmax 52.25 thin)
review "$thin"
cp "$TAKIBI_HARDWARE_HOME/fmax/$base.txt" "$tmp/base.keep"
base5() {  # base5 COMMENT...: a +5% base table with these comment lines
  { for c in "$@"; do echo "$c"; done
    for s in 1 2 3 4 5; do echo "designs/soc/build/seed$s/nextpnr.log clk 52.50 50.00"; done
  } >"$TAKIBI_HARDWARE_HOME/fmax/$base.txt"
}
base5
out=$(publish --no-push "$clone" "$thin" 2>&1) || fail "a thin clock was refused against a legacy base: $out"
claim
base5 "# oss-cad-suite 2026-12-19" "# pnr-args designs/soc/build --freq 50 --placer-heap-timingweight 30"
out=$(publish --no-push "$clone" "$thin" 2>&1) || fail "a thin clock was refused against a like base: $out"
claim
base5 "# oss-cad-suite 2026-01-01" "# pnr-args designs/soc/build --freq 50 --placer-heap-timingweight 30"
refused "a thin clock against another suite's base" "is a new clock under the" "$clone" "$thin"
base5 "# oss-cad-suite 2026-12-19" "# pnr-args designs/soc/build --freq 50"
refused "a thin clock against other nextpnr arguments" "is a new clock under the" "$clone" "$thin"
cp "$tmp/base.keep" "$TAKIBI_HARDWARE_HOME/fmax/$base.txt"
g -C "$clone" reset -q --hard "$seed"

# A cache miss: the base rev is synthesized (its planted ci writes the
# nextpnr report, +10%) and its table cached.
mv "$TAKIBI_HARDWARE_HOME/fmax/$base.txt" "$tmp/base.fmax"
out=$(TAKIBI_PUBLISH_SYNTH_TARGET=ci publish --no-push "$clone" "$seed" 2>&1) ||
  fail "a base cache miss was refused: $out"
grep -q "no cached fmax for base" <<<"$out" || fail "a cache miss did not synthesize the base: $out"
cmp -s "$TAKIBI_HARDWARE_HOME/fmax/$base.txt" "$tmp/base.fmax" ||
  fail "the synthesized base table differs: $(cat "$TAKIBI_HARDWARE_HOME/fmax/$base.txt")"
claim

# A peripheral-only diff: the light tier, no review, no hardware-linux-sim,
# no riscv-formal matrix.
g -C "$clone" reset -q --hard "$base"
: >"$tmp/hls.ran"
: >"$tmp/formal.ran"
light=$(commit_file ip/fb/src/fb.ml fb light)
out=$(publish --no-push "$clone" "$light" 2>&1) || fail "a peripheral diff was refused: $out"
grep -q '^rtl-tier: peripheral' "$TAKIBI_HARDWARE_HOME/publish/$light/tier.log" ||
  fail "a peripheral-only diff did not take the light tier"
[ ! -s "$tmp/hls.ran" ] || fail "the light tier ran hardware-linux-sim"
claim
[ ! -s "$tmp/formal.ran" ] || fail "the light tier ran the riscv-formal matrix"
claim
g -C "$clone" reset -q --hard "$green"

# A green run of an explicit rev behind the clone's HEAD pushes exactly it;
# the board lease is busy, so the rev is owed in the bump commit.
g -C "$clone" commit -q --allow-empty -m after
out=$(publish "$clone" "$green" 2>&1) || fail "a green fast-forward was refused: $out"
[ "$(remote_main)" = "$green" ] || fail "the remote's main is not the published rev"
claim
[ "$(lock_commit)" = "$green" ] || fail "hardware.lock was not bumped to $green"
[ -z "$(git -C "$tree" status --porcelain)" ] || fail "the bump left the tree dirty"
[ "$(git -C "$tree" diff --name-only HEAD~1 HEAD | tr '\n' ' ')" = "hardware.lock scripts/fpga_smoke_owed.tsv " ] ||
  fail "the bump commit is not hardware.lock and the owed row"
grep -q "^$green	.*lease busy" "$tree/scripts/fpga_smoke_owed.tsv" ||
  fail "a busy board lease left no owed row"
claim
[ ! -s "$tmp/smoke.ran" ] || fail "the smoke ran while owed"
claim

# #1836: the board lease is free, but the smoke gives up waiting for another
# lease (takibi-hardware #47: a land's allcheck hold outlived 2700 s). The rev
# is owed as a lease timeout, not as a smoke failure, and the publish passes.
# The plain failure after it keeps its own reason and fails the publish.
smoke_owed_case() {  # smoke_owed_case NAME SMOKE_SCRIPT EXPECT_OK REASON NOT_REASON
  local rev out rc=0
  printf '%s\n' "$2" >"$tmp/smoke.sh"
  : >"$tmp/smoke.ran"
  rev=$(commit_in_clone true "$1")
  review "$rev"
  out=$(SMOKE=1 publish "$clone" 2>&1) || rc=$?
  if [ "$3" = 1 ]; then [ "$rc" = 0 ] || fail "$1 failed the publish: $out"
  else [ "$rc" != 0 ] || fail "$1 passed the publish: $out"; fi
  [ -s "$tmp/smoke.ran" ] || fail "$1: the smoke did not run on a free board lease"
  [ "$(lock_commit)" = "$rev" ] || fail "$1: hardware.lock was not bumped to $rev"
  grep -q "^$rev	.*$4" "$tree/scripts/fpga_smoke_owed.tsv" ||
    fail "$1: the owed row does not say '$4': $(grep "^$rev" "$tree/scripts/fpga_smoke_owed.tsv")"
  ! grep -q "^$rev	.*$5" "$tree/scripts/fpga_smoke_owed.tsv" ||
    fail "$1: the owed row says '$5'"
  claim
}
smoke_owed_case "a smoke lease timeout" \
  "echo 'FAIL resource-lease: rpi5 was still held after 2700s by land' >&2; exit 1" \
  1 "lease timeout, board not reached: rpi5 was still held after 2700s" "failed after publish"
smoke_owed_case "a failed smoke" "echo 'no hello on uart' >&2; exit 1" \
  0 "failed after publish" "lease timeout"
echo 'exit 0' >"$tmp/smoke.sh"

echo "PASS hardware-publish controls: $cases claims -- a dirty clone, a clone without hardware.lock's remote, a non-fast-forward rev, a red make ci and a dirty hardware.lock are refused with nothing pushed, the ci clone lies outside every takibi tree and dune project (one planted inside is refused), --no-push only runs ci, a green rev is pushed exactly and bumped in its own commit; and (#1689) an unlisted or core diff takes the core tier with hardware-linux-sim, a core diff without its review marker, a lane without lockstep and an fmax fall past the seed slack are refused, a peripheral-only diff takes the light tier, a busy board lease leaves an owed row in the bump commit, (#1836) a smoke that timed out on a lease is owed as a lease timeout and passes while a failed smoke is owed as a failure and fails, a base fmax cache miss synthesizes the base and caches its table, and (#1839) a seed that did not converge is named in the output and the fmax record while the older layout and all-routed seeds report none, and (#1692) the fmax record names the pinned OSS CAD Suite and each build's nextpnr arguments, and (#1932) a base clock is compared only when built with the same suite and arguments, a legacy base table matching any, and (#1919) the core tier runs the full riscv-formal matrix and the light tier does not, (#1985) make ci and the matrix get TAKIBI_VCPU_LEASE_RUN, a planted core bug it catches and a run without a passing check are refused"
