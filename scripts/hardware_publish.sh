#!/usr/bin/env bash
# Publish one takibi-hardware commit to its main, then bump hardware.lock
# (GitHub issue #1654; maintainer decision 2026-12-10). Agents publish
# takibi-hardware only through this script, and the permission settings
# allow only it, never a bare `git push` to takibi-hardware.
#
#   hardware_publish.sh [--no-push] <clone> [<rev>]   (rev defaults to HEAD)
#
# --no-push stops after a green make ci: nothing is pushed or committed.
#
# 1. The clone must have no uncommitted changes and a remote whose URL is
#    hardware.lock's URL (that remote is the one pushed to). Its main is
#    fetched, and <rev> must fast-forward it: no rebase, no force.
# 2. Under #1635's land wait and the host-wide `hardware-checkout` lease
#    (scripts/resource_lease.sh, as `fpga_i9.sh hw-ci`), takibi-hardware's own
#    `make ci` runs in a fresh clone of exactly <rev>, with the hardware
#    toolchain's environment. Red refuses.
# 3. main is fetched again (it may have moved during ci) and exactly <rev> is
#    pushed to it, as a plain fast-forward push.
# 4. In this repository, hardware.lock's COMMIT becomes <rev> in a commit of
#    its own on the current branch; it lands through the normal land.
#
# This repository's hardware.lock must have no uncommitted changes. The ci
# clone and its log live in TAKIBI_HARDWARE_HOME/publish/<rev>/ (default
# ~/.takibi-hardware), outside every dune project: under this repository's
# _build, takibi-hardware's dune walked up to takibi's dune-project and
# make ci failed (#1654's first real run). scripts/check_hardware_publish_controls.sh
# runs every refusal against local bare repositories.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

fail() { echo "FAIL hardware-publish: $*" >&2; exit 1; }

no_push=0
[ "${1:-}" = --no-push ] && { no_push=1; shift; }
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
resource_lease_acquire hardware-checkout hardware-publish || exit 1
out=${TAKIBI_HARDWARE_HOME:-$HOME/.takibi-hardware}/publish/$rev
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

if [ "$no_push" = 1 ]; then
  echo "hardware-publish: make ci green at $rev; --no-push, nothing pushed (log $out/ci.log)" >&2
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
git -C "$root" commit -q -m "hardware.lock: takibi-hardware ${rev:0:9}

Published by scripts/hardware_publish.sh after a clean make ci at $rev
(was ${old:0:9})." -- hardware.lock
echo "hardware-publish: hardware.lock bumped to $rev in $(git -C "$root" rev-parse --short HEAD)" >&2
