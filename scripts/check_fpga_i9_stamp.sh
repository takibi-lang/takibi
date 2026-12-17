#!/usr/bin/env bash
# Controls for scripts/fpga_i9_stamp.sh (#1838): a stamped bitstream passes;
# a stamp for another hardware commit, a changed bitstream, a missing stamp
# and a missing bitstream are each refused. No board needed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=fpga_i9_stamp.sh
. "$root/scripts/fpga_i9_stamp.sh"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail=0
cases=0
expect() {
  local want=$1 name=$2
  shift 2
  cases=$((cases + 1))
  if "$@" 2>"$t/err"; then got=pass; else got=refused; fi
  if [ "$got" != "$want" ]; then
    echo "FAIL check_fpga_i9_stamp: $name: $got, expected $want" >&2
    cat "$t/err" >&2
    fail=1
  fi
}
printf 'bits' >"$t/top.bit"
stamp_write "$t/top.bit" aaaa
expect pass matching "stamp_verify" "$t/top.bit" aaaa
expect refused other-commit stamp_verify "$t/top.bit" bbbb
expect refused dirty-commit stamp_verify "$t/top.bit" aaaa-dirty
printf 'other' >"$t/top.bit"
expect refused changed-bitstream stamp_verify "$t/top.bit" aaaa
stamp_write "$t/top.bit" aaaa
rm "$t/top.bit.stamp"
expect refused missing-stamp stamp_verify "$t/top.bit" aaaa
stamp_write "$t/top.bit" aaaa
rm "$t/top.bit"
expect refused missing-bitstream stamp_verify "$t/top.bit" aaaa
[ "$cases" -gt 0 ] || { echo "FAIL check_fpga_i9_stamp: no cases ran" >&2; exit 1; }
[ "$fail" = 0 ] || exit 1
echo "PASS fpga-i9-stamp-controls: $cases cases -- a matching stamp passes; a stamp for another commit, a changed bitstream, a missing stamp and a missing bitstream are refused"
