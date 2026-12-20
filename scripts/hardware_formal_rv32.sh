#!/usr/bin/env bash
# riscv-formal on the takibi-hardware RV32 cores: run `make formal-rv32` in
# the takibi-hardware checkout of hardware.lock (or TAKIBI_HARDWARE_DIR) --
# on the multi-cycle RV32I core (#1690, stage 1) and, from the
# takibi-hardware commit of #1915 on, on the pipelined RV32IM core (stage
# 2): the instruction checks and reg, pc_fwd, pc_bwd, causal and unique,
# each core followed by its planted-bug control that must fail.
# riscv-formal itself is pinned by commit in that checkout's
# formal/riscv-formal.lock and fetched into TAKIBI_HARDWARE_HOME/downloads;
# yosys, sby and yices come from its pinned OSS CAD Suite
# (scripts/with-toolchain.sh pinned). As hardware_linux_sim.sh, the hardware
# opam switch stays in a subshell. JOBS=<n> bounds the parallel solvers
# (default 8, so other worktrees keep CPUs). It holds the host-wide
# `hardware-checkout` lease, as fpga_i9.sh hw-ci does: the shared checkout's
# build directories are not safe for two concurrent runs.
# --smoke runs `make formal-rv32-smoke` instead, the subset in
# takibi-hardware's make ci (#1947). hardware_publish.sh runs the full
# matrix on every core-tier rev (#1919).
set -euo pipefail
target=formal-rv32
if [ "${1:-}" = --smoke ]; then target=formal-rv32-smoke; shift; fi
[ $# -eq 0 ] || { echo "usage: hardware_formal_rv32.sh [--smoke]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
hw=$("$root/scripts/fetch_hardware.sh")
# shellcheck source=resource_lease.sh
. "$root/scripts/resource_lease.sh"
resource_lease_acquire hardware-checkout "hardware-$target" || exit 1
(
  cd "$hw"
  unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
  unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
  [ -f formal/riscv-formal.lock ] || {
    echo "hardware_formal_rv32: $hw has no formal/riscv-formal.lock (takibi-hardware before #1690)" >&2
    exit 1
  }
  scripts/toolchain.sh install
  eval "$(scripts/toolchain.sh env)"
  grep -q "^$target:" Makefile || {
    echo "hardware_formal_rv32: $hw has no $target target (takibi-hardware before #1947)" >&2
    exit 1
  }
  JOBS=${JOBS:-8} scripts/with-toolchain.sh pinned make "$target"
)
