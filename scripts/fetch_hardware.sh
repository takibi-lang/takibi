#!/usr/bin/env bash
# Check out the takibi-hardware commit pinned in hardware.lock and print its
# directory. The checkout lives under TAKIBI_HARDWARE_HOME (default
# ~/.takibi-hardware, the hardware repository's own toolchain home, which the
# devcontainer bind-mounts so every clone shares it). It is detached at the
# pinned commit and refused if it has local changes.
#
# TAKIBI_HARDWARE_DIR=<clone> uses that clone as is, for paired changes.
# TAKIBI_HARDWARE_REV=<hash> checks out that commit instead of the pinned one.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
lock=$root/hardware.lock
url=$(sed -n 's/^URL=//p' "$lock")
commit=$(sed -n 's/^COMMIT=//p' "$lock")
# TAKIBI_HARDWARE_REV=<full hash> checks out another published commit of the
# same URL instead (#1689: the SoC lanes take the candidate rev this way).
commit=${TAKIBI_HARDWARE_REV:-$commit}
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "fetch_hardware: $commit (hardware.lock COMMIT or TAKIBI_HARDWARE_REV) is not a full hash" >&2; exit 1; }

if [ -n "${TAKIBI_HARDWARE_DIR:-}" ]; then
  echo "fetch_hardware: using TAKIBI_HARDWARE_DIR=$TAKIBI_HARDWARE_DIR" >&2
  echo "$TAKIBI_HARDWARE_DIR"
  exit 0
fi

home=${TAKIBI_HARDWARE_HOME:-$HOME/.takibi-hardware}
dir=$home/checkouts/$commit
mkdir -p "$home/checkouts"
exec 9>"$home/checkouts/.lock"
flock 9
if [ ! -d "$dir/.git" ]; then
  tmp=$(mktemp -d "$home/checkouts/.tmp.XXXXXX")
  git -C "$tmp" init -q
  git -C "$tmp" fetch -q --depth 1 "$url" "$commit"
  git -C "$tmp" -c advice.detachedHead=false checkout -q FETCH_HEAD
  mv "$tmp" "$dir"
fi
head=$(git -C "$dir" rev-parse HEAD)
if [ "$head" != "$commit" ]; then
  echo "fetch_hardware: $dir is at $head, hardware.lock says $commit" >&2
  exit 1
fi
if [ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]; then
  echo "fetch_hardware: $dir has local changes; use TAKIBI_HARDWARE_DIR for edits" >&2
  exit 1
fi
echo "$dir"
