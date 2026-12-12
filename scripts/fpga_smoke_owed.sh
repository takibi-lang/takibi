#!/usr/bin/env bash
# The owed fpga-i9-kernel-smoke runs (GitHub issue #1689, maintainer decision
# 2026-12-12). hardware_publish.sh runs the board smoke after a publish when
# the fpga-i9 lease is free; when it is not, it records the published rev
# here as owed, in the hardware.lock bump commit itself. A passing
# fpga-i9-kernel-smoke (scripts/fpga_i9.sh) clears every row: the board then
# runs the pinned RTL, which every earlier owed rev led up to. The weekly
# full tier (make riscv-tier RISCV_TIER=full) reports open rows.
#
#   fpga_smoke_owed.sh add REV REASON   append a row (rev, UTC date, reason)
#   fpga_smoke_owed.sh clear            drop every row (after a passing smoke)
#   fpga_smoke_owed.sh report           print open rows; exit 0 either way
#
# TAKIBI_FPGA_OWED=<file> names another file (the controls use it).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
file=${TAKIBI_FPGA_OWED:-$root/scripts/fpga_smoke_owed.tsv}
header='# Owed fpga-i9-kernel-smoke runs (scripts/fpga_smoke_owed.sh): REV<TAB>DATE<TAB>REASON'

rows() { [ -f "$file" ] && grep -v '^#' "$file" | grep -v '^$' || true; }

case "${1:-}" in
  add)
    [ $# -eq 3 ] || { echo "usage: $0 add REV REASON" >&2; exit 2; }
    [[ $2 =~ ^[0-9a-f]{40}$ ]] || { echo "fpga-smoke-owed: $2 is not a full hash" >&2; exit 2; }
    [ -f "$file" ] || echo "$header" >"$file"
    printf '%s\t%s\t%s\n' "$2" "$(date -u +%Y-%m-%d)" "$3" >>"$file"
    ;;
  clear)
    n=$(rows | wc -l)
    echo "$header" >"$file"
    [ "$n" -eq 0 ] || echo "fpga-smoke-owed: cleared $n owed row(s) in $file; commit it" >&2
    ;;
  report)
    n=$(rows | wc -l)
    if [ "$n" -eq 0 ]; then
      echo "fpga-smoke-owed: no owed fpga-i9-kernel-smoke runs"
    else
      echo "fpga-smoke-owed: $n owed fpga-i9-kernel-smoke run(s):"
      rows | sed 's/^/  /'
    fi
    ;;
  *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
