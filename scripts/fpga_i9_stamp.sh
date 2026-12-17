# shellcheck shell=bash
# Bitstream stamps for scripts/fpga_i9.sh (#1556, #1838): a bitstream built
# for the board carries `<bit>.stamp` with the hardware commit it was built
# from and its sha256. Every load -- fpga_i9.sh's own openFPGALoader call and
# the takibi-hardware hdmi-check recipes, which load by themselves -- is
# preceded by stamp_verify against the commit hardware.lock (or
# TAKIBI_HARDWARE_DIR) names. scripts/check_fpga_i9_stamp.sh holds the
# controls (a mismatched commit or hash is refused).

stamp_write() {
  local bit=$1 commit=$2
  printf 'commit=%s\nsha256=%s\n' "$commit" \
    "$(sha256sum "$bit" | cut -d' ' -f1)" >"$bit.stamp"
}

stamp_verify() {
  local bit=$1 commit=$2 stamp=$1.stamp
  if [ ! -f "$bit" ] ||
     [ "$(sed -n 's/^commit=//p' "$stamp" 2>/dev/null)" != "$commit" ] ||
     [ "$(sed -n 's/^sha256=//p' "$stamp")" != "$(sha256sum "$bit" | cut -d' ' -f1)" ]; then
    echo "FAIL fpga-i9: $bit does not match its stamp for hardware commit $commit" >&2
    return 1
  fi
  echo "fpga-i9: loading $bit (hardware $commit, sha256 $(sed -n 's/^sha256=//p' "$stamp"))" >&2
}
