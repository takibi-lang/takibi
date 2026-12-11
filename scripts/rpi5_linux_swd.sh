#!/usr/bin/env bash
# Keep the RPi5 board lease across cold observation, Linux and recovery.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$root/scripts/resource_lease.sh"
stub="$root/kernel/build/rpi5/jtag_stub.img"
setup="$root/scripts/rpi5_linux_swd.cfg"

usage() {
    echo "usage: $0 session | observe NEW_CAPTURE | launch CAPTURE REVIEW_JSON NEW_STAGE [planner options]" >&2
    exit 2
}

action=${1:-}
case "$action" in
    session)
        [ "$#" -eq 1 ] || usage
        resource_lease_acquire rpi5 "rpi5-linux-cold-swd"
        export RPI5_LINUX_COLD_SESSION=1
        echo "RPi5 lease held. Keep this shell open through serial inspection and cold recovery."
        echo "Physically power-cycle into the identified SD stub before observing."
        bash --norc -i
        exit
        ;;
    observe) [ "$#" -eq 2 ] || usage ;;
    launch) [ "$#" -ge 5 ] || usage ;;
    *) usage ;;
esac

[ "${RPI5_LINUX_COLD_SESSION:-}" = 1 ] &&
    [ "${TAKIBI_RESOURCE_LEASE_HELD:-}" = rpi5 ] || {
    echo "start an RPi5 Linux SWD session before touching the board" >&2
    exit 1
}
resource_lease_acquire rpi5 "rpi5-linux-cold-swd"
[ -s "$stub" ] || {
    echo "build the existing resident stub with make rpi5-jtag-stub" >&2
    exit 1
}
uart=${RPI5_SERIAL_DEV:-$("$root/scripts/rpi5_uart_dev.sh")}
[ -c "$uart" ] || {
    echo "RPi5 UART device not found: $uart" >&2
    exit 1
}
# The Makefile's validated RPI5_SWD_SPEED (#1665); 1000 suits a slower probe.
speed=${RPI5_SWD_SPEED:-30000}
[[ "$speed" =~ ^[1-9][0-9]*$ ]] || usage

if [ "$action" = observe ]; then
    capture=$(realpath -m "$2")
    mkdir "$capture"
    cp "$stub" "$capture/resident-stub.img"
    work=$capture
else
    capture=$(realpath "$2")
    review=$(realpath "$3")
    work=$(realpath -m "$4")
    shift 4
    cmp "$stub" "$capture/resident-stub.img"
    python3 "$root/scripts/prepare_rpi5_linux_swd.py" "$@" \
        --dtb "$capture/cold.dtb" --observation "$capture" --review "$review" --out "$work"
    cp "$capture"/{cold.dtb,peer-state.txt,resident-stub.img} "$work/"
    cp "$review" "$work/firmware-review.json"
    llvm-mc-20 --triple=aarch64-none-elf --filetype=obj \
        "$root/scripts/rpi5_linux_swd_publish.S" -o "$work/publish.o"
    llvm-objcopy-20 -O binary "$work/publish.o" "$work/publish.bin"
    test -s "$work/publish.bin"
    test "$(stat -c %s "$work/publish.bin")" -le 16384
fi

cd "$work"
if timeout --foreground "${RPI5_LINUX_SWD_TIMEOUT:-1800}" \
    openocd -f interface/cmsis-dap.cfg -f "$root/kernel/platform/rpi5/jtag/bcm2712.cfg" \
    -c "adapter speed $speed" -c "set rpi5_linux_action $action" \
    -c 'gdb_port disabled' -c 'tcl_port disabled' -c 'telnet_port disabled' \
    -f "$setup" >swd.log 2>&1 &&
    grep -Fxq "rpi5-linux: $action completed" swd.log
then
    resource_lease_board_ok
else
    cat swd.log >&2
    if grep -Eiq 'timed out|target not examined|failed to read memory|failed to write memory' swd.log; then
        resource_lease_board_failed
    fi
    echo "RPi5 Linux $action failed. Check the captured state before any retry." >&2
    exit 1
fi
if [ "$action" = observe ]; then
    sha256sum cold.dtb peer-state.txt resident-stub.img swd.log >capture.sha256
fi
cat swd.log
