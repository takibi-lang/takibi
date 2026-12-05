#!/usr/bin/env bash
# Fetch the TLA+ model-checking tools at pinned versions, verify them by
# sha256, and print the directory they live in (GitHub issue #601).
#
#   tla2tools.jar  TLC, the explicit-state model checker, and SANY, the parser
#   apalache       the symbolic model checker; here its type checker and a
#                  shallow check, so the specs stay Apalache-ready
#   z3             the SMT solver that re-checks every refinement range the
#                  compiler derives (GitHub issue #952,
#                  scripts/buildcheck_range_obligations.py)
#   cvc5           optional independent SMT replay (--cvc5, GitHub issue #1055)
#
# Where. Outside the repository, so `make clean` (which removes _build/) never
# deletes them. The default is the directory the devcontainer already binds
# from the host for cross-session state (~/.takibi-sessions), so the tools
# survive a container rebuild and every clone on the machine shares one copy.
# Its name is about sessions rather than a cache; the tools sit in their own
# `cache/model-tools/` subtree to keep the two uses apart. Without that
# directory (CI, a machine outside the devcontainer) the fallback is
# ~/.cache/takibi. TAKIBI_MODEL_TOOLS_DIR overrides both.
#
# Concurrency. Several clones may run this at once. Each download goes to a
# private temporary directory, is verified, and is moved into place with one
# rename, so a reader never sees a partial file; a lost race finds the other
# writer's identical copy already there.
#
# Versions and checksums are the whole contract and live only here. The
# Apalache sum is the one its release publishes in sha256sum.txt; tla2tools.jar
# ships none, so its sum was recorded on first download (2026-09-26). Z3's
# release ships none either; its sum was recorded on first download
# (2026-10-23). The glibc-2.35 build runs on Ubuntu 22.04 and later (the
# devcontainer and the CI runners are 24.04).
#
# Requires java (21 or later: Apalache 0.62 is built for it), curl, tar,
# unzip and sha256sum. Idempotent: with both
# tools present and verified it downloads nothing.
set -euo pipefail

with_cvc5=0
case "$#:${1:-}" in
    0:) ;;
    1:--cvc5) with_cvc5=1 ;;
    *) echo "usage: $0 [--cvc5]" >&2; exit 2 ;;
esac
if [ "$with_cvc5" = 1 ] &&
   { [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != x86_64 ]; }; then
    echo "fetch_model_tools: the pinned cvc5 asset requires Linux x86_64" >&2
    exit 1
fi

TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
TLA_URL="https://github.com/tlaplus/tlaplus/releases/download/v${TLA_VERSION}/tla2tools.jar"

APALACHE_VERSION=0.62.2
APALACHE_SHA256=765f610537281a0f25b8c30f2554f19523e2859c824e80e62276653ee23c10e2
APALACHE_URL="https://github.com/apalache-mc/apalache/releases/download/v${APALACHE_VERSION}/apalache-${APALACHE_VERSION}.tgz"

Z3_VERSION=4.13.4
Z3_SHA256=93f91f9c6f4a00a041c19fc7a74adc1f441c8244ce70d486e19abcd89c6a014b
Z3_URL="https://github.com/Z3Prover/z3/releases/download/z3-${Z3_VERSION}/z3-${Z3_VERSION}-x64-glibc-2.35.zip"

CVC5_VERSION=1.4.2
# SHA-256 published with the official tagged release's Linux x86_64 asset.
CVC5_SHA256=7eb18f8c814c36a46c5a7d003983e9cfbc4b0a9828d6dd596239291bd4cc61d8
CVC5_URL="https://github.com/cvc5/cvc5/releases/download/cvc5-${CVC5_VERSION}/cvc5-Linux-x86_64-static.zip"

if [ -n "${TAKIBI_MODEL_TOOLS_DIR:-}" ]; then
    root="$TAKIBI_MODEL_TOOLS_DIR"
elif [ -d "$HOME/.takibi-sessions" ]; then
    root="$HOME/.takibi-sessions/cache/model-tools"
else
    root="${XDG_CACHE_HOME:-$HOME/.cache}/takibi/model-tools"
fi
mkdir -p "$root"

for tool in java curl tar unzip sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "fetch_model_tools: $tool is required and was not found" >&2
        exit 1
    }
done

verify() {  # file expected-sha256
    [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]
}

tla_dir="$root/tla2tools-$TLA_VERSION"
if [ ! -f "$tla_dir/tla2tools.jar" ] ||
   ! verify "$tla_dir/tla2tools.jar" "$TLA_SHA256"; then
    work="$(mktemp -d "$root/.tla2tools.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    curl -fsSL -o "$work/tla2tools.jar" "$TLA_URL"
    if ! verify "$work/tla2tools.jar" "$TLA_SHA256"; then
        echo "fetch_model_tools: tla2tools.jar $TLA_VERSION failed its sha256 check" >&2
        exit 1
    fi
    rm -rf "$tla_dir.stale"
    [ -e "$tla_dir" ] && mv "$tla_dir" "$tla_dir.stale"
    mv "$work" "$tla_dir" 2>/dev/null || rm -rf "$work"
    rm -rf "$tla_dir.stale"
    trap - EXIT
fi

apalache_dir="$root/apalache-$APALACHE_VERSION"
if [ ! -x "$apalache_dir/bin/apalache-mc" ]; then
    work="$(mktemp -d "$root/.apalache.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    curl -fsSL -o "$work/apalache.tgz" "$APALACHE_URL"
    if ! verify "$work/apalache.tgz" "$APALACHE_SHA256"; then
        echo "fetch_model_tools: apalache $APALACHE_VERSION failed its sha256 check" >&2
        exit 1
    fi
    tar -xzf "$work/apalache.tgz" -C "$work"
    # The archive holds one top-level directory, apalache-<version>/.
    mv "$work/apalache-$APALACHE_VERSION" "$apalache_dir" 2>/dev/null || true
    rm -rf "$work"
    trap - EXIT
    [ -x "$apalache_dir/bin/apalache-mc" ] || {
        echo "fetch_model_tools: apalache $APALACHE_VERSION unpacked without bin/apalache-mc" >&2
        exit 1
    }
fi

z3_dir="$root/z3-$Z3_VERSION"
if [ ! -x "$z3_dir/bin/z3" ]; then
    work="$(mktemp -d "$root/.z3.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    curl -fsSL -o "$work/z3.zip" "$Z3_URL"
    if ! verify "$work/z3.zip" "$Z3_SHA256"; then
        echo "fetch_model_tools: z3 $Z3_VERSION failed its sha256 check" >&2
        exit 1
    fi
    unzip -q "$work/z3.zip" -d "$work"
    # The archive holds one top-level directory, z3-<version>-x64-glibc-2.35/.
    mv "$work/z3-$Z3_VERSION-x64-glibc-2.35" "$z3_dir" 2>/dev/null || true
    rm -rf "$work"
    trap - EXIT
    [ -x "$z3_dir/bin/z3" ] || {
        echo "fetch_model_tools: z3 $Z3_VERSION unpacked without bin/z3" >&2
        exit 1
    }
fi

if [ "$with_cvc5" = 1 ]; then
    cvc5_dir="$root/cvc5-$CVC5_VERSION"
    if [ ! -x "$cvc5_dir/bin/cvc5" ]; then
        work="$(mktemp -d "$root/.cvc5.XXXXXX")"
        trap 'rm -rf "$work"' EXIT
        curl -fsSL -o "$work/cvc5.zip" "$CVC5_URL"
        if ! verify "$work/cvc5.zip" "$CVC5_SHA256"; then
            echo "fetch_model_tools: cvc5 $CVC5_VERSION failed its sha256 check" >&2
            exit 1
        fi
        unzip -q "$work/cvc5.zip" '*/bin/cvc5' -d "$work"
        candidate="$work/cvc5-Linux-x86_64-static"
        [ -x "$candidate/bin/cvc5" ] || {
            echo "fetch_model_tools: cvc5 $CVC5_VERSION unpacked without bin/cvc5" >&2
            exit 1
        }
        mv -T --no-clobber "$candidate" "$cvc5_dir"
        [ -x "$cvc5_dir/bin/cvc5" ] || {
            echo "fetch_model_tools: cvc5 cache entry is incomplete: $cvc5_dir" >&2
            exit 1
        }
        rm -rf "$work"
        trap - EXIT
    fi
fi

echo "$root"
