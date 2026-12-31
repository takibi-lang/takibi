#!/usr/bin/env bash
# opam-switch.sh OCAML_VERSION PACKAGE... -- give the devcontainer its opam
# switch (GitHub issue #2910). updateContentCommand runs it;
# devcontainer.json holds the packages, their pins and OPAMROOT.
#
# The opam root is on the ~/.takibi-sessions bind mount, one directory per
# distribution release and OCaml version, so a rebuilt container finds the
# switch that an earlier one compiled. Clones and containers of one release
# share the root, as takibi-hardware's containers share theirs.
#
# The switch is named takibi-<OCaml>-<hash>, over the packages given here,
# the dependencies in takibi.opam and the system's LLVM version. When one of
# them changes, a new switch is compiled and the old one stays for the
# containers that still name it; a complete switch is not modified. The
# container's own shells select their switch with OPAMSWITCH; nothing here
# depends on the current switch of the shared root. Another opam root does not
# know this OPAMSWITCH: unset it before running takibi-hardware's
# scripts/toolchain.sh by hand (the wrappers under scripts/ do).
#
# To compile the switch again: `opam switch remove <name>`, then run this
# script or rebuild the container. To remove every switch of one release:
# delete its directory under ~/takibi-sessions/cache/opam on the host, with
# no container using it.
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "usage: $0 OCAML_VERSION PACKAGE..." >&2
    exit 2
fi
version=$1
shift
cd "$(dirname "$0")/.."
export OPAMYES="${OPAMYES:-1}"
unset OPAMSWITCH

. /etc/os-release
root="$HOME/.takibi-sessions/cache/opam/$ID-$VERSION_ID-ocaml-$version"
if [ "${OPAMROOT:-}" != "$root" ]; then
    echo "opam-switch: OPAMROOT is '${OPAMROOT:-}', but this system needs '$root'" \
         "(devcontainer.json containerEnv)" >&2
    exit 1
fi

llvm="$(llvm-config-20 --version)"
depends="$(sed -n '/^depends: \[/,/^\]/p' takibi.opam)"
hash="$(printf '%s\n' "$llvm" "$depends" "$@" | sha256sum | cut -c1-12)"
switch="takibi-$version-$hash"
complete="$root/$switch/.takibi-complete"

has_switch() {
    local names
    names="$(opam switch list --short)"
    grep -qxF "$switch" <<<"$names"
}

# Two containers creating a switch at once take turns. The lock is beside the
# root, which opam init wants to create itself.
mkdir -p "$(dirname "$root")"
exec 9>"$root.lock"
flock 9

[ -f "$root/config" ] || opam init --bare --disable-sandboxing --no-setup

if [ ! -e "$complete" ]; then
    # What an interrupted run left.
    if has_switch; then opam switch remove "$switch"; fi
    rm -rf "${root:?}/${switch:?}"

    # opam installs missing system packages itself; the image has no lists.
    sudo apt-get update
    opam update
    opam switch create "$switch" "ocaml-base-compiler.$version" --no-switch
    # What dune-project asks for, then the tools of devcontainer.json.
    opam install --switch="$switch" --deps-only --with-test .
    opam install --switch="$switch" "$@"
    : >"$complete"
fi

# opam installs system packages a dependency needs, into the container that
# compiled the switch. A later container needs them too.
depexts="$(opam list --switch="$switch" --installed --depexts --short)"
missing=()
for package in $depexts; do
    dpkg -s "$package" >/dev/null 2>&1 || missing+=("$package")
done
if [ "${#missing[@]}" -gt 0 ]; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends "${missing[@]}"
fi

# The rc files are the container's own; they name the switch through this file.
cat >"$HOME/.takibi-opam-env" <<EOF
export OPAMSWITCH=$switch
eval "\$(opam env --switch=$switch --set-switch)"
EOF
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    grep -qxF '. "$HOME/.takibi-opam-env"' "$rc" 2>/dev/null ||
        echo '. "$HOME/.takibi-opam-env"' >>"$rc"
done

echo "opam-switch: $switch in $root"
others="$(opam switch list --short | grep '^takibi-' | grep -vxF "$switch" || true)"
if [ -n "$others" ]; then
    echo "opam-switch: other switches there (remove the ones nothing uses):"
    printf '  %s\n' $others
fi
