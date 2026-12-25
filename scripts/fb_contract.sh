#!/usr/bin/env bash
# The framebuffer register contract (GitHub issue #1628, maintainer
# decision D60 Q2 (b)). takibi-hardware's ip/fb/src/fb_contract.ml is the
# single source; its ip/fb/bin/contract.exe prints the Takibi file that is
# checked in here as kernel/drivers/video/fb_contract.tkb.
#
#   fb_contract.sh check     regenerate from the checkout pinned in
#                            hardware.lock and fail on any difference
#   fb_contract.sh update    rewrite the checked-in file (after bumping
#                            hardware.lock)
#   fb_contract.sh compile <takibi> <build-dir>
#                            compile the checked-in file for riscv32, with
#                            the unused check off (a contract defines more
#                            than one driver uses)
#
# check and update build the hardware checkout with its own toolchain in a
# subshell (as scripts/hardware_linux_sim.sh does), so the hardware opam
# switch never reaches this repository's PATH. TAKIBI_HARDWARE_DIR=<clone>
# uses a local clone for paired changes.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
file=$root/kernel/drivers/video/fb_contract.tkb

generate() {
  local hw
  hw=$("$root/scripts/fetch_hardware.sh")
  (
    cd "$hw"
    unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
    unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
    export DUNE_ROOT="$PWD"
    eval "$(scripts/toolchain.sh env)"
    if [ ! -f ip/fb/bin/contract.ml ]; then
      echo "FAIL fb-contract: $hw has no ip/fb/bin/contract.ml (hardware.lock predates #1628)" >&2
      exit 1
    fi
    dune build --root . ./ip/fb/bin/contract.exe >&2
    ./_build/default/ip/fb/bin/contract.exe tkb
  )
}

case "${1:-}" in
  check)
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    generate > "$tmp"
    if ! diff -u "$file" "$tmp"; then
      echo "FAIL fb-contract: $file differs from the pinned takibi-hardware contract; run make fb-contract-update" >&2
      exit 1
    fi
    echo "PASS fb-contract: $file matches the pinned contract"
    ;;
  update)
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    generate > "$tmp"
    mv "$tmp" "$file"
    trap - EXIT
    echo "fb-contract: wrote $file"
    ;;
  compile)
    takibi=$2
    out=$3
    mkdir -p "$out"
    "$takibi" "$file" --target riscv32-unknown-none-elf --regions --require-global-protection -o "$out/fb_contract.o"
    echo "PASS fb-contract-compile: $file compiles for riscv32"
    ;;
  *)
    echo "usage: fb_contract.sh check | update | compile <takibi> <build-dir>" >&2
    exit 2
    ;;
esac
