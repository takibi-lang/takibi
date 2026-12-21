#!/usr/bin/env bash
# Publish one takibi-hardware commit to its main, then bump hardware.lock
# (GitHub issue #1654; maintainer decision 2026-12-10). Agents publish
# takibi-hardware only through this script, and the permission settings
# allow only it, never a bare `git push` to takibi-hardware.
#
#   hardware_publish.sh [--no-push] [--issue N] <clone> [<rev>]
#                                         (rev defaults to HEAD)
#
# --no-push stops after the checks below: nothing is pushed or committed.
# --issue N names the takibi-hardware issue the change belongs to; a core
# change needs it (step 2c).
#
# 1. The clone must have no uncommitted changes and a remote whose URL is
#    hardware.lock's URL (that remote is the one pushed to). Its main is
#    fetched, and <rev> must fast-forward it: no rebase, no force.
# 2. Under #1635's land wait and the host-wide `hardware-checkout` lease
#    (scripts/resource_lease.sh, as `fpga_i9.sh hw-ci`), takibi-hardware's own
#    `make ci` runs in a fresh clone of exactly <rev>, with the hardware
#    toolchain's environment. Red refuses.
# 2b. Tiers (#1689, maintainer decision 2026-12-12): scripts/riscv_tier.py
#    --rtl classifies main..<rev> by scripts/rtl_tiers.tsv as core or
#    peripheral (an unlisted path is core). Every tier: Takibi's SoC-sim
#    lanes ($soc_lanes) run on <rev>'s ci clone (TAKIBI_HARDWARE_DIR), and
#    each lane's log must show a nonzero lockstep comparison against the
#    reference ISS; and every clock's final nextpnr fmax must keep the rule
#    rtl_tiers.tsv sets against main's (cached per rev under
#    TAKIBI_HARDWARE_HOME/fmax, synthesized on a miss).
# 2c. Core tier only: hardware-linux-sim boots Linux on <rev>, and issue N
#    on takibi-hardware must carry a second reader's review, a comment with
#    the line "RTL-REVIEW rev=<rev> reviewer=<name>". Without it nothing is
#    pushed.
# 2d. Core tier only (#1919, maintainer decision (B) 2026-12-20): the full
#    riscv-formal matrix, `make hardware-formal-rv32` on <rev>'s ci clone
#    (both cores' checks and their planted-bug controls, 1-2 h). A red run,
#    or a log without a passing check, refuses. takibi-hardware's make ci
#    (step 2) carries only its smoke subset (#1947).
# 3. main is fetched again (it may have moved during ci) and exactly <rev> is
#    pushed to it, as a plain fast-forward push.
# 4. In this repository, hardware.lock's COMMIT becomes <rev> in a commit of
#    its own on the current branch; it lands through the normal land.
# 5. fpga-i9-kernel-smoke runs on the new lock when the fpga-i9 board lease
#    is free; otherwise the rev is recorded as owed in
#    scripts/fpga_smoke_owed.tsv, in the bump commit (#1689, #1687). A smoke
#    that gave up waiting for a lease is owed as a lease timeout, not as a
#    smoke failure, and does not fail the publish (#1836).
#
# This repository's hardware.lock must have no uncommitted changes. The ci
# clone and its log live in TAKIBI_HARDWARE_HOME/publish/<rev>/ (default
# ~/.takibi-hardware), outside every dune project: under this repository's
# _build, takibi-hardware's dune walked up to takibi's dune-project and
# make ci failed (#1654's first real run). scripts/slowcheck_hardware_publish_controls.sh
# runs every refusal against local bare repositories.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

fail() { echo "FAIL hardware-publish: $*" >&2; exit 1; }

no_push=0
issue=
while [ $# -gt 0 ]; do
  case $1 in
    --no-push) no_push=1; shift ;;
    --issue) [ $# -ge 2 ] || fail "--issue needs a number"; issue=$2; shift 2 ;;
    *) break ;;
  esac
done
[ -z "$issue" ] || [[ $issue =~ ^[0-9]+$ ]] || fail "--issue $issue is not a number"
# The SoC-sim lanes every RTL publish runs (#1689). Each prints the
# simulator's lockstep line (boot_soc in run_riscv32_bare_qemutest.py).
soc_lanes=${TAKIBI_PUBLISH_SOC_LANES:-riscv32-bare-soc riscv32-kernel-soc riscv32-kernel-soc-fb}
[ $# -ge 1 ] && [ $# -le 2 ] || { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
clone=$(cd "$1" && pwd) || fail "no clone at $1"
rev_arg=${2:-HEAD}
lock=$root/hardware.lock

url=$(sed -n 's/^URL=//p' "$lock")
[ -n "$url" ] || fail "hardware.lock has no URL"
[ -z "$(git -C "$root" status --porcelain -- hardware.lock)" ] ||
  fail "$lock has uncommitted changes"

# -- 1. the clone, its remote, fast-forward ---------------------------------
git -C "$clone" rev-parse --git-dir >/dev/null 2>&1 || fail "$clone is not a git clone"
[ -z "$(git -C "$clone" status --porcelain)" ] ||
  fail "$clone has uncommitted or untracked changes; commit them or use a clean clone"
rev=$(git -C "$clone" rev-parse --verify -q "$rev_arg^{commit}") ||
  fail "$rev_arg is not a commit in $clone"
remote=
for r in $(git -C "$clone" remote); do
  if [ "$(git -C "$clone" remote get-url "$r")" = "$url" ]; then remote=$r; break; fi
done
[ -n "$remote" ] || fail "$clone has no remote with hardware.lock's URL $url"

fast_forward() {
  git -C "$clone" fetch -q "$remote" main || fail "cannot fetch main from $remote ($url)"
  main=$(git -C "$clone" rev-parse FETCH_HEAD)
  git -C "$clone" merge-base --is-ancestor "$main" "$rev" ||
    fail "$rev does not fast-forward $remote main ($main); rebase it in the clone first"
}
fast_forward
echo "hardware-publish: $rev fast-forwards $remote main ($main)" >&2

# -- 2. make ci in a clean checkout of exactly <rev> ------------------------
# shellcheck source=vcpu_lease.sh
. "$root/scripts/vcpu_lease.sh"
resource_lease_land_wait hardware-publish || exit 1
# #1985: takibi-hardware's heavy solver runs (formal-rv32-smoke in make ci,
# the full formal-rv32 matrix in step 2d) hold the host-wide vCPU lease with
# a fixed solver count when this names the lease runner; unset, they run
# unleased (#1984: an unleased matrix pushed a leased smoke past its budget).
export TAKIBI_VCPU_LEASE_RUN="$root/scripts/vcpu_lease_run.sh"
resource_lease_acquire hardware-checkout hardware-publish || exit 1
hwhome=${TAKIBI_HARDWARE_HOME:-$HOME/.takibi-hardware}
out=$hwhome/publish/$rev
rm -rf "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
d=$out
while [ "$d" != / ]; do
  d=$(dirname "$d")
  [ ! -e "$d/dune-project" ] && [ ! -e "$d/dune-workspace" ] ||
    fail "the ci clone $out is inside the dune project $d; set TAKIBI_HARDWARE_HOME elsewhere"
done
git clone -q --no-checkout "$clone" "$out/src"
git -C "$out/src" -c advice.detachedHead=false checkout -q --detach "$rev"
[ "$(git -C "$out/src" rev-parse HEAD)" = "$rev" ] || fail "checkout is not at $rev"
echo "hardware-publish: make ci at $rev (log $out/ci.log)" >&2
if ! (
  unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
  unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
  cd "$out/src"
  eval "$(scripts/toolchain.sh env)"
  make --no-print-directory ci
) >"$out/ci.log" 2>&1; then
  tail -n 20 "$out/ci.log" >&2
  fail "make ci is red at $rev; nothing pushed (log $out/ci.log)"
fi
[ -z "$(git -C "$out/src" status --porcelain --untracked-files=no)" ] ||
  fail "make ci changed tracked files at $rev; nothing pushed"

echo "hardware-publish: make ci green at $rev" >&2

# -- 2b. tiers: SoC-sim lanes with lockstep, the fmax margin ----------------
python3 "$root/scripts/riscv_tier.py" --rtl "$clone" "$main" "$rev" >"$out/tier.log" ||
  fail "cannot classify $main..$rev (log $out/tier.log)"
tier=$(sed -n 's/^rtl-tier: //p' "$out/tier.log")
case $tier in core|peripheral) ;; *) fail "no RTL tier for $main..$rev (log $out/tier.log)" ;; esac
echo "hardware-publish: RTL tier $tier ($out/tier.log)" >&2
if [ "$tier" = core ] && [ -z "$issue" ]; then
  fail "a core change needs --issue N (the takibi-hardware issue that carries its review)"
fi

in_hw() {  # in_hw CMD...: run in the ci clone with the hardware toolchain
  ( unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
    unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
    cd "$out/src"
    export DUNE_ROOT="$PWD"
    eval "$(scripts/toolchain.sh env)"; "$@" )
}
in_takibi() {  # in_takibi LOG TARGET: a Takibi make target on <rev>
  ( unset MAKEFLAGS MFLAGS MAKELEVEL
    TAKIBI_HARDWARE_DIR=$out/src make --no-print-directory -C "$root" "$2" ) >"$1" 2>&1
}

if [ "$tier" = core ]; then
  # hardware-linux-sim also builds the simulator the SoC lanes use.
  echo "hardware-publish: hardware-linux-sim on $rev (log $out/hardware-linux-sim.log)" >&2
  in_takibi "$out/hardware-linux-sim.log" hardware-linux-sim ||
    fail "hardware-linux-sim failed on $rev; nothing pushed (log $out/hardware-linux-sim.log)"
  # 2d (#1919): the full riscv-formal matrix. run.sh prints "PASS <check>"
  # per proved check; a log without one proved nothing.
  echo "hardware-publish: hardware-formal-rv32 on $rev (log $out/hardware-formal-rv32.log)" >&2
  in_takibi "$out/hardware-formal-rv32.log" hardware-formal-rv32 ||
    fail "riscv-formal (hardware-formal-rv32) failed on $rev; nothing pushed (log $out/hardware-formal-rv32.log)"
  grep -q '^PASS ' "$out/hardware-formal-rv32.log" ||
    fail "riscv-formal ran no passing check on $rev; nothing pushed (log $out/hardware-formal-rv32.log)"
else
  in_hw make --no-print-directory soc-i9-images >"$out/soc-build.log" 2>&1 &&
    in_hw dune build ./designs/soc_i9/sim/main.exe ./sw/linux/boot/boot.bin \
      >>"$out/soc-build.log" 2>&1 ||
    fail "cannot build the SoC simulator at $rev (log $out/soc-build.log)"
fi
for lane in $soc_lanes; do
  echo "hardware-publish: $lane on $rev (log $out/$lane.log)" >&2
  in_takibi "$out/$lane.log" "$lane" ||
    fail "$lane failed on $rev; nothing pushed (log $out/$lane.log)"
  grep -Eq '^\[sim\] [0-9]+ cycles .*, [1-9][0-9]* instructions in lockstep' "$out/$lane.log" ||
    fail "$lane ran without a lockstep comparison against the reference ISS; nothing pushed (log $out/$lane.log)"
done

# fmax (#1692): one nextpnr seed's fmax moves by up to 10% on the same
# netlist, so takibi-hardware's `make fmax-seeds` places and routes every
# synthesized design again with each of SEEDS; riscv_tier.py compares the
# median per design and target clock. Tables are "LOG CLOCK ACHIEVED
# TARGET", one line per seed log and clock (the last report per clock is
# the routed design's). A seed that did not converge (#1839, takibi-hardware
# #59: fmax_seed.sh writes "timeout <s>" to seed<n>/result and keeps the
# partial log as nextpnr.timeout.log) has no nextpnr.log, so it adds no
# row; the table records it as a "# not-converged SEEDDIR RESULT" comment,
# which riscv_tier.py skips, and the publish output names it. A seed
# directory without a result file is the older layout and reads as routed.
seeds=$(python3 "$root/scripts/riscv_tier.py" --fmax-seeds) || fail "no fmax seed count"
fmax_seeds() {  # fmax_seeds SRC: make fmax-seeds there with the hardware toolchain
  ( unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
    unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
    # The rev's pinned suite, which fmax_table records (#1692).
    unset OSS_CAD_SUITE_DATE
    cd "$1"
    eval "$(scripts/toolchain.sh env)"
    make --no-print-directory fmax-seeds SEEDS="$(seq -s ' ' 1 "$seeds")" )
}
fmax_seeds "$out/src" >"$out/fmax-seeds.log" 2>&1 ||
  fail "make fmax-seeds failed at $rev (log $out/fmax-seeds.log)"
fmax_table() {  # fmax_table SRC OUT
  local log conf
  # What produced the figures (#1692): the rev's pinned OSS CAD Suite and
  # each build's nextpnr arguments (takibi-hardware's fmax_seed.sh writes
  # them, without seed and paths, to seed<n>/pnr-args). Comments, which
  # riscv_tier.py reads only to compare like with like (#1932); a rev older
  # than either records nothing for it, which matches any record.
  conf=$1/toolchain/oss-cad-suite.conf
  { [ ! -f "$conf" ] || sed -n 's/^OSS_CAD_SUITE_DATE=/# oss-cad-suite /p' "$conf"
    find "$1" -path '*/seed[0-9]*/pnr-args' -not -path '*/_build/*' | sort | while read -r log; do
      log=${log#"$1/"}
      printf '# pnr-args %s %s\n' "${log%/seed[0-9]*/pnr-args}" "$(cat "$1/$log")"
    done | sort -u
  } >"$2"
  find "$1" -path '*/seed[0-9]*/nextpnr.log' -not -path '*/_build/*' | sort | while read -r log; do
    grep -E "Max frequency for clock +'[^']*': +[0-9.]+ MHz \((PASS|FAIL) at [0-9.]+ MHz\)" "$log" |
      sed -E "s/.*clock +'([^']*)': +([0-9.]+) MHz \((PASS|FAIL) at ([0-9.]+) MHz\).*/\1 \2 \4/" |
      awk -v f="${log#"$1/"}" '{ got[$1] = $2; want[$1] = $3 }
        END { for (c in got) print f, c, got[c], want[c] }'
  done >>"$2"
  find "$1" -path '*/seed[0-9]*/result' -not -path '*/_build/*' | sort | while read -r log; do
    read -r first rest <"$log" || true
    [ "${first:-}" = routed ] ||
      echo "# not-converged ${log#"$1/"} ${first:-empty}${rest:+ $rest}"
  done >>"$2"
}
fmax_unconverged() {  # fmax_unconverged TABLE: the non-converged seeds, one line
  sed -n 's/^# not-converged //p' "$1" | tr '\n' ';' | sed 's/;$//; s/;/; /g'
}
fmax_table "$out/src" "$out/fmax.txt"
grep -q '^[^#]' "$out/fmax.txt" || fail "no Max frequency line in any seed nextpnr.log under $out/src"
unconverged=$(fmax_unconverged "$out/fmax.txt")
[ -z "$unconverged" ] ||
  echo "hardware-publish: fmax seed(s) did not converge at $rev: $unconverged ($out/fmax.txt)" >&2
# The base rev's table is cached per published rev; synthesize only on a miss.
base_fmax=$hwhome/fmax/$main.txt
if [ ! -s "$base_fmax" ]; then
  echo "hardware-publish: no cached fmax for base $main; synthesizing it" >&2
  base_src=$hwhome/publish/$main-base
  rm -rf "$base_src"
  git clone -q --no-hardlinks "$clone" "$base_src" &&
    git -C "$base_src" checkout -q --detach "$main" &&
    ( unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
      unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
      cd "$base_src"; eval "$(scripts/toolchain.sh env)"
      make "${TAKIBI_PUBLISH_SYNTH_TARGET:-synth}" ) >"$out/base-synth.log" 2>&1 &&
    fmax_seeds "$base_src" >>"$out/base-synth.log" 2>&1 ||
    fail "cannot synthesize base $main and its fmax seeds (log $out/base-synth.log)"
  mkdir -p "$hwhome/fmax"
  fmax_table "$base_src" "$base_fmax"
  base_unconverged=$(fmax_unconverged "$base_fmax")
  [ -z "$base_unconverged" ] ||
    echo "hardware-publish: fmax seed(s) did not converge at base $main: $base_unconverged ($base_fmax)" >&2
fi
python3 "$root/scripts/riscv_tier.py" --fmax-check "$base_fmax" "$out/fmax.txt" \
    >"$out/fmax.log" 2>&1 ||
  fail "fmax rule broken (nextpnr's estimates are optimistic): $(grep REFUSED "$out/fmax.log" | tr '\n' ' ')${unconverged:+seeds that did not converge: $unconverged; }nothing pushed (log $out/fmax.log)"
echo "hardware-publish: fmax rule holds against $main ($out/fmax.log)" >&2
# This rev's table is the base for the next publish.
mkdir -p "$hwhome/fmax"
cp "$out/fmax.txt" "$hwhome/fmax/$rev.txt"

# -- 2c. core tier: the second reader's review on the issue -----------------
if [ "$tier" = core ]; then
  slug=$(sed -E 's#^https://github.com/##; s#\.git$##' <<<"$url")
  marker="RTL-REVIEW rev=$rev reviewer="
  ${TAKIBI_PUBLISH_GH:-gh} issue view "$issue" -R "$slug" --json comments \
      -q '.comments[].body' >"$out/review.txt" 2>"$out/review.err" ||
    fail "cannot read takibi-hardware issue $issue's comments (log $out/review.err)"
  grep -Eq "^RTL-REVIEW rev=$rev reviewer=[^ ]+" "$out/review.txt" ||
    fail "core change without a second reader's review: issue $issue has no '$marker<name>' line; nothing pushed"
  echo "hardware-publish: review recorded on takibi-hardware issue $issue" >&2
fi

if [ "$no_push" = 1 ]; then
  echo "hardware-publish: checks green at $rev ($tier tier); --no-push, nothing pushed (log $out)" >&2
  exit 0
fi

# -- 3. push exactly <rev> --------------------------------------------------
fast_forward
git -C "$clone" push -q "$remote" "$rev:refs/heads/main" ||
  fail "push of $rev to $remote main was refused"
echo "hardware-publish: pushed $rev to $remote main ($url)" >&2

# -- 4. the hardware.lock bump ----------------------------------------------
old=$(sed -n 's/^COMMIT=//p' "$lock")
if [ "$old" = "$rev" ]; then
  echo "hardware-publish: hardware.lock already names $rev" >&2
  exit 0
fi
sed -i "s/^COMMIT=.*/COMMIT=$rev/" "$lock"

# -- 5. the board smoke, or the owed row (#1689, #1687) ----------------------
owed_file=scripts/fpga_smoke_owed.tsv
smoke=owed
# Probe the board lease without holding it: the smoke takes it itself.
lease_free() {
  local lockf
  lockf=$(resource_lease_dir)/fpga-i9.lock
  mkdir -p "${lockf%/*}"
  ( exec 9>"$lockf"; flock -n 9 )
}
if [ "${TAKIBI_PUBLISH_SMOKE:-1}" = 1 ] && lease_free; then
  if (unset MAKEFLAGS MFLAGS MAKELEVEL
      FPGA_I9_FLASH_KERNEL=1 make --no-print-directory -C "$root" fpga-i9-kernel-smoke) \
      >"$out/fpga-i9-kernel-smoke.log" 2>&1; then
    smoke=passed
  elif timeout_line=$(grep -m1 '^FAIL resource-lease: ' "$out/fpga-i9-kernel-smoke.log"); then
    # The smoke never reached the board: a lease it takes (fpga-i9, or a
    # land's allcheck hold) outlived resource_lease.sh's wait. That is owed
    # like a busy lease, not a smoke failure (#1836, takibi-hardware #47).
    "$root/scripts/fpga_smoke_owed.sh" add "$rev" "fpga-i9-kernel-smoke lease timeout, board not reached: ${timeout_line#FAIL resource-lease: } (log $out/fpga-i9-kernel-smoke.log)"
    smoke=lease-timeout
  else
    "$root/scripts/fpga_smoke_owed.sh" add "$rev" "fpga-i9-kernel-smoke failed after publish (log $out/fpga-i9-kernel-smoke.log)"
    smoke=failed
  fi
else
  "$root/scripts/fpga_smoke_owed.sh" add "$rev" "fpga-i9 lease busy at publish"
fi
git -C "$root" commit -q -m "hardware.lock: takibi-hardware ${rev:0:9}

Published by scripts/hardware_publish.sh after a clean make ci, the
$tier tier's checks and fpga-i9-kernel-smoke: $smoke at $rev
(was ${old:0:9})." -- hardware.lock "$owed_file"
echo "hardware-publish: hardware.lock bumped to $rev in $(git -C "$root" rev-parse --short HEAD); fpga-i9-kernel-smoke $smoke" >&2
[ "$smoke" != failed ] || fail "fpga-i9-kernel-smoke failed on the published $rev; it is recorded as owed (log $out/fpga-i9-kernel-smoke.log)"
