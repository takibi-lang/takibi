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
set -euo pipefail
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL hardware-publish control: $*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export TAKIBI_SESSION_REGISTRY="$tmp/registry" TAKIBI_RESOURCE_LEASE_TIMEOUT=5
export TAKIBI_HARDWARE_HOME="$tmp/hwhome"
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home"
mkdir -p "$HOME"
g() { git -c user.name=c -c user.email=c@c -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

# The remote (bare) and an agent's clone of it.
g init -q --bare "$tmp/remote.git"
g clone -q "$tmp/remote.git" "$tmp/seed" 2>/dev/null
mkdir -p "$tmp/seed/scripts"
printf '#!/bin/sh\n' >"$tmp/seed/scripts/toolchain.sh"
chmod +x "$tmp/seed/scripts/toolchain.sh"
printf 'ci:\n\ttrue\n' >"$tmp/seed/Makefile"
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
   "$repo_root/scripts/resource_lease.sh" "$tree/scripts/"
printf 'URL=%s\nCOMMIT=%s\n' "$tmp/remote.git" "$base" >"$tree/hardware.lock"
printf '_build/\n' >"$tree/.gitignore"
g init -q "$tree"
g -C "$tree" add -A
g -C "$tree" commit -qm tree
export GIT_AUTHOR_NAME=c GIT_AUTHOR_EMAIL=c@c GIT_COMMITTER_NAME=c GIT_COMMITTER_EMAIL=c@c
publish() { "$tree/scripts/hardware_publish.sh" "$@"; }
commit_in_clone() {  # commit_in_clone CI_RESULT MESSAGE
  printf 'ci:\n\t%s\n' "$1" >"$clone/Makefile"
  g -C "$clone" commit -q --allow-empty -am "$2" >/dev/null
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

# A green run of an explicit rev behind the clone's HEAD pushes exactly it.
g -C "$clone" commit -q --allow-empty -m after
out=$(publish "$clone" "$green" 2>&1) || fail "a green fast-forward was refused: $out"
[ "$(remote_main)" = "$green" ] || fail "the remote's main is not the published rev"
claim
[ "$(lock_commit)" = "$green" ] || fail "hardware.lock was not bumped to $green"
[ -z "$(git -C "$tree" status --porcelain)" ] || fail "the bump left the tree dirty"
[ "$(git -C "$tree" diff --name-only HEAD~1 HEAD)" = hardware.lock ] ||
  fail "the bump commit touches more than hardware.lock"
claim

echo "PASS hardware-publish controls: $cases claims -- a dirty clone, a clone without hardware.lock's remote, a non-fast-forward rev, a red make ci and a dirty hardware.lock are refused with nothing pushed, the ci clone lies outside every takibi tree and dune project (one planted inside is refused), --no-push only runs ci, and a green rev is pushed exactly and bumped in its own commit"
