#!/usr/bin/env bash
# Resolves the ttyACM* device that is the Raspberry Pi Debug Probe's UART
# cable, as opposed to the STM32 board's own ST-Link VCP -- both now show
# up as ttyACM* nodes on this host (confirmed: ttyACM0/ttyACM1 have swapped
# meaning across at least one reboot already), so identify by
# /dev/serial/by-id label (built by udev from the USB device's own
# vendor/product string, stable across replug/enumeration order), never by
# ttyACM number.
#
# The devcontainer bind-mounts the host's /dev at /dev-host; a checkout run
# directly on Linux sees the same links under /dev. Try the mount first so
# the devcontainer keeps its current path, then the host path, and use the
# first directory that actually contains a matching probe.
set -euo pipefail

BY_ID_DIRS=(/dev-host/serial/by-id /dev/serial/by-id)

candidates=()
used_dir=
for dir in "${BY_ID_DIRS[@]}"; do
    [ -d "$dir" ] || continue
    dir_candidates=()
    for link in "$dir"/usb-*; do
        [ -e "$link" ] || continue
        target=$(readlink -f "$link")
        case "$target" in
            */ttyACM*) ;;
            *) continue ;;
        esac
        case "$(basename "$link")" in
            *Raspberry_Pi_Debug_Probe*) dir_candidates+=("$target") ;;
        esac
    done
    if [ "${#dir_candidates[@]}" -gt 0 ]; then
        candidates=("${dir_candidates[@]}")
        used_dir=$dir
        break
    fi
done

if [ "${#candidates[@]}" -eq 0 ]; then
    echo "error: no Raspberry Pi Debug Probe ttyACM device found under ${BY_ID_DIRS[*]}" >&2
    exit 1
elif [ "${#candidates[@]}" -gt 1 ]; then
    echo "error: multiple candidate ttyACM devices found under $used_dir, ambiguous: ${candidates[*]}" >&2
    exit 1
fi

echo "${candidates[0]}"
