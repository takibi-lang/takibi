#!/usr/bin/env bash
# Boot Linux on the pinned takibi-hardware SoC RTL in Verilator
# (`make soc-i9-sim` there): fetch the pinned commit, install its pinned
# toolchain into TAKIBI_HARDWARE_HOME if missing, and run the boot in a
# subshell, so the hardware opam switch never reaches this repository's PATH.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
hw=$("$root/scripts/fetch_hardware.sh")
(
  cd "$hw"
  # The takibi Makefile exports its dune root and lock; they must not
  # reach the hardware build.
  unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
  unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
  scripts/toolchain.sh install
  eval "$(scripts/toolchain.sh env)"
  scripts/toolchain.sh check
  make soc-i9-sim
)
