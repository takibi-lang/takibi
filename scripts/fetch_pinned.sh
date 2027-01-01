#!/usr/bin/env bash
# Fetch one pinned package for a Makefile rule (GitHub issues #1355, #1533).
#
#   fetch_pinned.sh URL SHA256 OUT
#
# An outside server drops or replaces old files, so three places are tried in
# this order: $TAKIBI_PINNED_CACHE (CI keeps it between runs; a file there is
# named by its sha256), this project's own release, and URL. All of them pass
# the same pinned sha256, and OUT appears only with the pinned bytes. A place
# that fails gives a WARN and the next one is tried.
#
# Alpine names a package alike for each architecture and a release has no
# directories, so the release holds an x86_64 package as x86_64-<file>.
#
# scripts/$release.json is the release's own manifest.json. A file that it
# does not list is not asked for there. docs/BUILD_CHECKS.md, "Changing a
# pinned package", says how to move to another release.
set -euo pipefail

release=fixtures-2026-12-27
releases=https://github.com/takibi-lang/takibi/releases/download

url=$1 sha=$2 out=$3
file=${url##*/}
case $url in */x86_64/*) file=x86_64-$file ;; esac
cached=${TAKIBI_PINNED_CACHE:+$TAKIBI_PINNED_CACHE/$sha}
manifest=${BASH_SOURCE[0]%/*}/$release.json
tmp=$out.$$.tmp
trap 'rm -f "$tmp"' EXIT
tried=

download() {
    local from=$1
    # A server that does not answer or stops sending must not hold the build.
    curl -sSLf --retry 3 --connect-timeout 20 --speed-time 30 "$from" -o "$tmp"
}

# take PLACE COMMAND...: the command fills $tmp. True if the bytes are right.
take() {
    local place=$1 why
    shift
    if ! "$@"; then
        why="could not be fetched from $place"
    elif ! echo "$sha  $tmp" | sha256sum -c --status -; then
        why="from $place does not have sha256 $sha"
    else
        echo "pinned-download: $file comes from $place"
        return 0
    fi
    echo "WARN pinned-download: $file $why" >&2
    tried+="${tried:+, }$place"
    return 1
}

if [ -f "$cached" ] && take "the cache $TAKIBI_PINNED_CACHE" cp "$cached" "$tmp"; then
    mv "$tmp" "$out"
    exit 0
fi
if grep -qF "\"sha256\": \"$sha\"" "$manifest" &&
        take "the release $release" download "$releases/$release/$file"; then
    :
elif ! take "$url" download "$url"; then
    echo "FAIL pinned-download: no place has $file with sha256 $sha; tried $tried" >&2
    exit 1
fi
if [ -n "$cached" ]; then
    mkdir -p "$TAKIBI_PINNED_CACHE"
    cp "$tmp" "$cached.$$.tmp"
    mv "$cached.$$.tmp" "$cached"
fi
mv "$tmp" "$out"
