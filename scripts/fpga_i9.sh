#!/usr/bin/env bash
# The Colorlight i9 FPGA board from this repository (GitHub issue #1631):
# build the takibi-hardware SoC pinned in hardware.lock, load it, watch its
# UART, and run takibi-hardware's own RTL checks. docs/FPGA_I9.md is the
# user guide; none of this is in a check aggregate.
#
#   fpga_i9.sh prog          SoC bitstream into FPGA SRAM (not persistent)
#   fpga_i9.sh kernel-prog   Takibi RV32 image into the SPI flash's kernel
#                            slot, then the SoC bitstream into SRAM; refused
#                            unless FPGA_I9_FLASH_KERNEL=1 (see the doc)
#   fpga_i9.sh kernel-smoke  kernel-prog, require the Takibi line on the UART
#   fpga_i9.sh mcu-smoke     the pinned i9 MCU (Dhrystone) into SRAM, require
#                            its result line on the UART: the board is alive
#   fpga_i9.sh term          picocom on the DAPLink serial port
#   fpga_i9.sh hdmi-dvi [MODE]  takibi-hardware's dvi_i9 colour bars into
#                            SRAM, capture the HDMI output, check the bars
#                            (MODE 640x480 or 1080p30; default: its Makefile's)
#   fpga_i9.sh hdmi-fb       the soc-fb harness kernel into the flash kernel
#                            slot (FPGA_I9_FLASH_KERNEL=1, as kernel-prog),
#                            soc_i9 FB=1 into SRAM, capture, check the bands
#   fpga_i9.sh hdmi-slides [FILE.tks]  slides (scripts/slides.py; default the
#                            test slides) in the harness kernel, written as
#                            hdmi-fb does; every slide is asked for over the
#                            UART, captured and compared
#   fpga_i9.sh hdmi-core-slides [FILE.tks]  the same check of the viewer
#                            in U (riscv32_core/program/viewer.tkb) that the
#                            linked kernel runs
#   fpga_i9.sh hdmi-linux-slides [FILE.tks]  the same check of the same viewer
#                            on Linux (scripts/run_riscv32_linux_slides.py)
#   fpga_i9.sh hw-ci [CHECK...]  takibi-hardware's make ci set and the extra
#                            checks its docs/WORKFLOW.md names, pass/fail each
#
# Every command that touches the board holds the host-wide `fpga-i9` lease
# (scripts/resource_lease.sh), so two sessions never drive the board at once.
# hw-ci holds `hardware-checkout` instead: the shared pinned checkout's
# build directories are not safe for two concurrent runs. The hardware
# toolchain's environment lives only in subshells, as in
# scripts/hardware_linux_sim.sh.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cmd=${1:-}
[ $# -gt 0 ] && shift

# The takibi Makefile exports its dune root and lock; they must not reach the
# hardware build.
hw_env() {
  unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL
  unset OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH OCAML_TOPLEVEL_PATH
  cd "$hw"
  eval "$(scripts/toolchain.sh env)"
}

hw_commit() {
  if [ -n "${TAKIBI_HARDWARE_DIR:-}" ]; then
    local c
    c=$(git -C "$hw" rev-parse HEAD)
    [ -z "$(git -C "$hw" status --porcelain --untracked-files=no)" ] || c="$c-dirty"
    echo "$c"
  else
    sed -n 's/^COMMIT=//p' "$root/hardware.lock"
  fi
}

uart_tty() {
  local t
  for t in ${FPGA_I9_TTY:-} /dev-host/serial/by-id/usb-ARM_DAPLink*-if01 \
           /dev/serial/by-id/usb-ARM_DAPLink*-if01; do
    [ -e "$t" ] && { echo "$t"; return 0; }
  done
  echo "FAIL fpga-i9: no DAPLink serial port (is the i9 ext board plugged in?" \
       "set FPGA_I9_TTY to override)" >&2
  return 1
}

# shellcheck source=fpga_i9_stamp.sh
. "$root/scripts/fpga_i9_stamp.sh"

lease() {
  # shellcheck source=resource_lease.sh
  . "$root/scripts/resource_lease.sh"
  resource_lease_acquire "$1" "$2" || exit 1
}

# Build the SoC bitstream outside the shared checkout and stamp it with the
# hardware commit and its hash; load_checked refuses a bitstream whose stamp
# does not match the commit hardware.lock (or TAKIBI_HARDWARE_DIR) names
# (#1556's guard; scripts/fpga_i9_stamp.sh).
soc_build() {
  local commit=$1 out=$2
  shift 2
  mkdir -p "$out"
  ( hw_env; make --no-print-directory -C designs/soc_i9 BUILD="$out" "$@" all ) >&2
  stamp_write "$out/top.bit" "$commit"
}

load_checked() {
  stamp_verify "$1" "$2" || return 1
  ( hw_env; openFPGALoader -b colorlight-i9 "$1" )
}

kernel_image() {
  local out=$root/kernel/build/riscv32_bare/fpga-i9
  make --no-print-directory -C "$root" build >&2
  PYTHONPATH=$root/scripts python3 -c \
    'import sys, run_riscv32_bare_qemutest as r; print(r.build(sys.argv[1], "soc", sys.argv[2]))' \
    "$root/_build/default/bin/main.exe" "$out"
}

# The soc_i9_fb.tkb harness (#1628) as the flat image the SoC boot ROM
# copies: the kernel whose colour bands hdmi-fb captures.
fb_kernel_image() {
  local out=$root/kernel/build/riscv32_kernel/fpga-i9-fb
  make --no-print-directory -C "$root" build >&2
  # build_kernel's tools print to stdout: only the image path may reach it.
  ( cd "$root" && PYTHONPATH=$root/scripts python3 -c \
    'import sys, run_riscv32_kernel_qemutest as r; r.build_kernel(sys.argv[1], sys.argv[2], platform=r.SOC_PLATFORMS["soc-fb"])' \
    "$root/_build/default/bin/main.exe" "$out" ) >&2
  echo "$out/kernel.bin"
}

# The slide viewer (soc_i9_slides.tkb, #1628) with the slide file $1, or the
# test slides when it is empty; the file it embeds stays beside the image.
slides_kernel_image() {
  local out=$root/kernel/build/riscv32_kernel/fpga-i9-slides
  make --no-print-directory -C "$root" build >&2
  ( cd "$root" && TAKIBI_SLIDES=$1 PYTHONPATH=$root/scripts python3 -c \
    'import shutil, sys, run_riscv32_kernel_qemutest as r; r.build_kernel(sys.argv[1], sys.argv[2], platform=r.SOC_PLATFORMS["soc-slides"]); shutil.copyfile(r.SLIDES_FILE, sys.argv[2] + "/deck.tks")' \
    "$root/_build/default/bin/main.exe" "$out" ) >&2
  echo "$out/kernel.bin"
}

# The same for the linked kernel (kernel/tests/riscv32_core/soc_i9_slides.tkb).
core_slides_kernel_image() {
  local out=$root/kernel/build/riscv32_core/fpga-i9-slides
  make --no-print-directory -C "$root" build >&2
  ( cd "$root" && TAKIBI_SLIDES=$1 PYTHONPATH=$root/scripts python3 -c \
    'import shutil, sys, run_riscv32_core_qemutest as r; r.slides_build(sys.argv[1], sys.argv[2]); shutil.copyfile(r.SLIDES_FILE, sys.argv[2] + "/deck.tks")' \
    "$root/_build/default/bin/main.exe" "$out" ) >&2
  echo "$out/kernel.bin"
}

# The same viewer on takibi-hardware's Linux (GitHub issue #2588).
linux_slides_image() {
  local out=$root/_build/riscv32-linux-slides/fpga-i9
  make --no-print-directory -C "$root" build >&2
  TAKIBI_SLIDES=$1 python3 "$root/scripts/run_riscv32_linux_slides.py" \
    --build-only "$root/_build/default/bin/main.exe" "$out" >&2
  cp "$out/kernel.files/slides.tks" "$out/deck.tks"
  echo "$out/kernel.bin"
}

flash_refusal() {
  echo "FAIL fpga-i9-$1: this writes the board's SPI flash (kernel slot" \
       "at $FLASH_KERNEL, replacing whatever is there). Set" \
       "FPGA_I9_FLASH_KERNEL=1 once that is agreed; see docs/FPGA_I9.md." >&2
  exit 1
}

# D45: openFPGALoader v1.2.0 reads the W25Q64's BP=7 (whole chip) as
# protecting only 0x400000-0x7fffff and so never unprotects before a
# 0x210000 write, which it then drops silently. Clear the protection bits on
# their own first (no data written); --verify catches the rest.
flash_kernel_slot() {
  # Slides make an image large. Past the end of the 8 MiB flash the address
  # may wrap to offset 0, which is never written.
  local size room=$((0x800000 - FLASH_KERNEL))
  size=$(stat -c %s "$1") || return 1
  if [ "$size" -gt "$room" ]; then
    echo "FAIL fpga-i9: $1 is $size bytes, the kernel slot holds $room" >&2
    return 1
  fi
  ( hw_env; openFPGALoader -b colorlight-i9 --unprotect-flash ) &&
  ( hw_env; openFPGALoader -b colorlight-i9 --unprotect-flash --verify \
      -o "$FLASH_KERNEL" -f "$1" )
}

# Offsets from designs/soc_i9/Makefile at the pinned commit (FLASH_KERNEL):
# the boot ROM copies the Image from this flash offset to RAM.
FLASH_KERNEL=0x210000

case "$cmd" in
  prog|kernel-prog|kernel-smoke|mcu-smoke|term|hw-ci|hdmi-dvi|hdmi-fb|hdmi-slides|hdmi-core-slides|hdmi-linux-slides) ;;
  *) sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac

hw=$("$root/scripts/fetch_hardware.sh")
commit=$(hw_commit)
soc_out=$root/_build/fpga-i9/$commit/soc

case "$cmd" in
  prog)
    soc_build "$commit" "$soc_out"
    lease fpga-i9 fpga-i9-prog
    load_checked "$soc_out/top.bit" "$commit"
    ;;
  kernel-prog|kernel-smoke)
    [ "${FPGA_I9_FLASH_KERNEL:-0}" = 1 ] || flash_refusal "$cmd"
    image=$(kernel_image)
    soc_build "$commit" "$soc_out"
    lease fpga-i9 "fpga-i9-$cmd"
    flash_and_load() {
      flash_kernel_slot "$image" && load_checked "$soc_out/top.bit" "$commit"
    }
    if [ "$cmd" = kernel-prog ]; then
      flash_and_load
    else
      export -f flash_and_load flash_kernel_slot load_checked stamp_verify hw_env
      export hw image soc_out commit FLASH_KERNEL
      mkdir -p "$root/_build/fpga-i9"
      python3 "$root/scripts/fpga_i9_uart.py" "$(uart_tty)" \
        'takibi riscv32 hello' "${FPGA_I9_TIMEOUT:-60}" \
        "$root/_build/fpga-i9/kernel-smoke.uart.log" -- bash -c flash_and_load
      # #1689: a pass on the RTL hardware.lock pins pays every owed smoke.
      if [ "$commit" = "$(sed -n 's/^COMMIT=//p' "$root/hardware.lock")" ]; then
        "$root/scripts/fpga_smoke_owed.sh" clear
      fi
    fi
    ;;
  mcu-smoke)
    mcu_out=$root/_build/fpga-i9/$commit/mcu
    mkdir -p "$mcu_out"
    ( hw_env; make --no-print-directory -C designs/mcu_i9 BUILD="$mcu_out" all ) >&2
    stamp_write "$mcu_out/top.bit" "$commit"
    lease fpga-i9 fpga-i9-mcu-smoke
    export -f load_checked stamp_verify hw_env
    export hw commit mcu_out
    python3 "$root/scripts/fpga_i9_uart.py" "$(uart_tty)" \
      'dhrystone: DMIPS/MHz=[0-9.]+' "${FPGA_I9_TIMEOUT:-90}" \
      "$root/_build/fpga-i9/mcu-smoke.uart.log" -- \
      bash -c 'load_checked "$mcu_out/top.bit" "$commit"'
    ;;
  hdmi-dvi)
    # takibi-hardware #47/#48: its hdmi-check loads the bars into SRAM,
    # captures them with the UVC dongle and checks them. The bitstream is
    # built here first, outside the shared checkout, so the lease covers only
    # the board; hdmi-check's own `all` then finds it up to date.
    mode=${1:-}
    mode_arg=()
    [ -n "$mode" ] && mode_arg=(MODE="$mode")
    dvi_out=$root/_build/fpga-i9/$commit/dvi-${mode:-default}
    mkdir -p "$dvi_out"
    ( hw_env; make --no-print-directory -C designs/dvi_i9 "${mode_arg[@]}" BUILD="$dvi_out" all ) >&2
    stamp_write "$dvi_out/top.bit" "$commit"
    lease fpga-i9 fpga-i9-hdmi-dvi
    echo "fpga-i9: hdmi-dvi ${mode:-default mode}, hardware $commit" >&2
    # #1838: hdmi-check runs openFPGALoader itself, so check the stamp here
    # and keep make from rebuilding the checked file (-o) before it loads.
    stamp_verify "$dvi_out/top.bit" "$commit"
    ( hw_env; make --no-print-directory -C designs/dvi_i9 "${mode_arg[@]}" BUILD="$dvi_out" \
        -o "$dvi_out/top.bit" FPGA_I9_LEASE_HELD=1 hdmi-check )
    ;;
  hdmi-fb)
    # takibi-hardware #47: soc_i9 FB=1 boots the fb harness kernel from the
    # flash kernel slot; its hdmi-check loads the SoC, waits, captures and
    # checks the bands. The slot keeps the harness image afterwards.
    [ "${FPGA_I9_FLASH_KERNEL:-0}" = 1 ] || flash_refusal "$cmd"
    image=$(fb_kernel_image)
    fb_out=$root/_build/fpga-i9/$commit/soc-fb
    soc_build "$commit" "$fb_out" FB=1
    lease fpga-i9 fpga-i9-hdmi-fb
    stamp_verify "$fb_out/top.bit" "$commit"
    flash_kernel_slot "$image"
    echo "fpga-i9: hdmi-fb, hardware $commit" >&2
    # #1838: as hdmi-dvi, hdmi-check loads the stamp-checked file unrebuilt.
    ( hw_env; make --no-print-directory -C designs/soc_i9 FB=1 BUILD="$fb_out" \
        -o "$fb_out/top.bit" FPGA_I9_LEASE_HELD=1 hdmi-check )
    ;;
  hdmi-slides|hdmi-core-slides|hdmi-linux-slides)
    # GitHub issue #1628 stage a. The flash slot keeps the slides afterwards.
    [ "${FPGA_I9_FLASH_KERNEL:-0}" = 1 ] || flash_refusal "$cmd"
    file=${1:-}
    [ -z "$file" ] || file=$(realpath -e "$file")
    first=()
    if [ "$cmd" = hdmi-core-slides ]; then
      image=$(core_slides_kernel_image "$file")
    elif [ "$cmd" = hdmi-linux-slides ]; then
      image=$(linux_slides_image "$file")
      # What the viewer says on Linux alone, so that no other kernel passes.
      first=(--first "slides: the screen is mapped through /dev/mem")
    else
      image=$(slides_kernel_image "$file")
    fi
    fb_out=$root/_build/fpga-i9/$commit/soc-fb
    soc_build "$commit" "$fb_out" FB=1
    tty=$(uart_tty)
    lease fpga-i9 "fpga-i9-$cmd"
    echo "fpga-i9: $cmd, hardware $commit" >&2
    slides_load() {
      flash_kernel_slot "$image" && load_checked "$fb_out/top.bit" "$commit"
    }
    export -f slides_load flash_kernel_slot load_checked stamp_verify hw_env
    export hw image fb_out commit FLASH_KERNEL
    FPGA_I9_LEASE_HELD=1 python3 "$root/scripts/fpga_i9_slides.py" "${first[@]}" "$tty" \
      "$(dirname "$image")/deck.tks" "$hw/scripts/hdmi_capture.sh" \
      "$root/_build/fpga-i9/slides" -- bash -c slides_load
    ;;
  term)
    tty=$(uart_tty)
    lease fpga-i9 fpga-i9-term
    exec picocom -b 115200 "$tty"
    ;;
  hw-ci)
    # takibi-hardware's `make ci` prerequisites in its order, then the checks
    # its docs/WORKFLOW.md names outside ci (formal's eqy-uart, sva-uart).
    # Board loads (i9-prog, jtag-test) are fpga-i9-* here; soc-i9-sim is
    # `make hardware-linux-sim`.
    all_checks="langcheck selftest test formal arch-test riscv-tests linux-model
      board-sim netlist-sim netlist-sim-i9 board-sim-i9 verilate synth names
      icebram-check ecpbram-check formal-eqy-uart formal-sva-uart"
    checks=${*:-$all_checks}
    lease hardware-checkout fpga-hw-ci
    logs=$root/_build/fpga-hw-ci/$commit
    mkdir -p "$logs"
    ( hw_env; scripts/toolchain.sh check ) >"$logs/toolchain.log" 2>&1 || {
      echo "FAIL fpga-hw-ci: hardware toolchain check failed ($logs/toolchain.log);" \
           "run make hardware-linux-sim once to install it" >&2
      exit 1
    }
    summary=$logs/summary.txt
    : >"$summary"
    failed=0
    for c in $checks; do
      case "$c" in
        formal-*) target=(-C formal "${c#formal-}") ;;
        *) target=("$c") ;;
      esac
      start=$(date +%s)
      if ( hw_env; make --no-print-directory "${target[@]}" ) >"$logs/$c.log" 2>&1; then
        r=PASS
      else
        r=FAIL; failed=$((failed + 1))
      fi
      line=$(printf '%-4s %-16s %5ss  %s' "$r" "$c" "$(( $(date +%s) - start ))" "$logs/$c.log")
      echo "$line" | tee -a "$summary"
    done
    echo "fpga-hw-ci: hardware $commit, $failed failed; summary $summary"
    [ "$failed" = 0 ]
    ;;
esac
