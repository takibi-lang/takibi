#!/usr/bin/env bash
# qemu-tick-window: parallel race-window churn and shell workloads need real vCPU parallelism (#1876)
# Boot the standalone QEMU kernel with its guest UART attached to this tty.
# This does not compare automated views: the point of this target is a human
# session in the BusyBox ash shell.
set -euo pipefail

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success -- a CI failure once reported exit 74 and not one line saying
# which command produced it. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# KERNEL_QEMU_SHELL_ELF runs another QEMU kernel through the same session, for
# a race-window kernel under the churn workload (GitHub issue #615).
ELF="${KERNEL_QEMU_SHELL_ELF:-$REPO_ROOT/kernel/build/qemu/kernel.elf}"
EXT2_IMAGE="$REPO_ROOT/kernel/build/user/ext2-shell.img"
EXT2_IMAGE="${KERNEL_SHELL_EXT2_IMAGE:-$EXT2_IMAGE}"
ARTIFACT_DIR="${KERNEL_QEMU_SHELL_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-shell-qemu}"
SHELL_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
QMP_SOCKET="$ARTIFACT_DIR/qmp.sock"
QMP_SHORT_DIR=""
# A Unix socket path is limited to 107 bytes. Past it QEMU refuses -qmp and
# exits before binding the UART, and the console then reports only that the
# UART never opened. A worker's worktree (.claude/worktrees/agent-*) makes
# the race-window churn artifact root that deep on its own (#719), so the
# socket then lives in a short temporary directory and the artifact path is
# a symlink to it; the QMP clients connect through its realpath.
if [ "$(printf '%s' "$QMP_SOCKET" | wc -c)" -gt 107 ]; then
    QMP_SHORT_DIR="$(mktemp -d /tmp/tk-qmp.XXXXXX)"
    mkdir -p "$ARTIFACT_DIR"
    ln -sfn "$QMP_SHORT_DIR/qmp.sock" "$QMP_SOCKET"
    QMP_SOCKET="$QMP_SHORT_DIR/qmp.sock"
fi
HTTP_BRIDGE_LOG="$ARTIFACT_DIR/http-bridge.log"
TRANSCRIPT_OVERRIDE="${KERNEL_SHELL_TRANSCRIPT:-}"

# The top-level Makefile normally enables -Oline, which captures a recipe's
# stdout/stderr until its command exits. This is an intentionally long-lived
# interactive command, so reconnect it to the invoking terminal before
# miniterm takes over. Keep measure-only mode pipe-friendly for automated
# readiness checks.
if [ "${KERNEL_QEMU_SHELL_MEASURE_ONLY:-0}" != 1 ] &&
        { [ ! -t 0 ] || [ ! -t 1 ]; }; then
    if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
        echo "error: kernelsh-qemu requires an interactive terminal" >&2
        exit 1
    fi
    exec </dev/tty >/dev/tty 2>&1
fi

if [ ! -f "$ELF" ] || [ ! -f "$EXT2_IMAGE" ]; then
    echo "error: kernel build products are missing; run 'make kernelbuild-qemu' first" >&2
    exit 1
fi

if ! python3 -c 'import serial' >/dev/null 2>&1; then
    echo "error: pyserial is required; install it with: sudo apt-get install python3-serial" >&2
    exit 1
fi

# A human session is allowed to mutate the mounted filesystem. Keep that
# experiment from changing the source fixture used by the next automated
# kernelcheck run.
mkdir -p "$ARTIFACT_DIR"
if [ -n "$TRANSCRIPT_OVERRIDE" ]; then
    TRANSCRIPT="$TRANSCRIPT_OVERRIDE"
    mkdir -p "$(dirname "$TRANSCRIPT")"
    if [ -e "$TRANSCRIPT" ]; then
        echo "error: refusing to overwrite UART transcript: $TRANSCRIPT" >&2
        exit 1
    fi
else
    TRANSCRIPT="$ARTIFACT_DIR/uart-transcript.log"
    rm -f "$TRANSCRIPT"
fi
cp "$EXT2_IMAGE" "$SHELL_EXT2_IMAGE"
rm -f "$QMP_SOCKET"

QEMU_SERIAL_PORT="${KERNEL_QEMU_SHELL_SERIAL_PORT:-17773}"
HTTP_PORT="${KERNEL_QEMU_SHELL_HTTP_PORT:-18080}"
# 0.0.0.0 lets a container publish the page (docker run -p); a container's
# loopback is not reachable from its host.
HTTP_ADDRESS="${KERNEL_QEMU_SHELL_HTTP_ADDRESS:-127.0.0.1}"
NETDEV_QEMU_PORT="${KERNEL_QEMU_SHELL_NETDEV_QEMU_PORT:-18081}"
NETDEV_PEER_PORT="${KERNEL_QEMU_SHELL_NETDEV_PEER_PORT:-18082}"
SKIP_NETWORK="${KERNEL_QEMU_SHELL_SKIP_NETWORK:-0}"
# GitHub issue #2380: with the peer and the bridge skipped, QEMU's own user
# network instead. The guest then reaches a server on this machine's loopback
# at 192.168.20.1, and nothing reaches the guest, so it takes no port.
USER_NETWORK="${KERNEL_QEMU_SHELL_USER_NETWORK:-0}"
if [ "$USER_NETWORK" = 1 ] && [ "$SKIP_NETWORK" != 1 ]; then
    echo "error: KERNEL_QEMU_SHELL_USER_NETWORK=1 needs KERNEL_QEMU_SHELL_SKIP_NETWORK=1" >&2
    exit 1
fi
# The human-facing default and automated smoke both retain HTTP forwarding.
# The smoke proves this exact interactive profile serves a real request.
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports QEMU_SERIAL_PORT HTTP_PORT NETDEV_QEMU_PORT \
    NETDEV_PEER_PORT
guard_ports=("tcp:$QEMU_SERIAL_PORT")
if [ "$SKIP_NETWORK" != 1 ]; then
    guard_ports+=("tcp:$HTTP_PORT" "udp:$NETDEV_QEMU_PORT" \
        "udp:$NETDEV_PEER_PORT")
fi
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu shell" \
    "${guard_ports[@]}" || exit 1
echo "[kernel/qemu] interactive UART session (Ctrl-] exits miniterm)"
if [ "$USER_NETWORK" = 1 ]; then
    echo "[kernel/qemu] QEMU user network: this machine's loopback is 192.168.20.1"
elif [ "$SKIP_NETWORK" = 1 ]; then
    echo "[kernel/qemu] network device omitted for terminal-path smoke"
else
    echo "[kernel/qemu] httpd bridge: http://127.0.0.1:$HTTP_PORT/ -> 192.168.20.2:8080${TAKIBI_SESSION:+ (session $TAKIBI_SESSION)}"
    # The console repeats this only when the guest announces its persistent
    # listener: this line is printed before a boot log long enough to scroll it
    # away, and the port differs per clone.
    export KERNEL_SHELL_HTTP_URL="http://127.0.0.1:$HTTP_PORT/"
fi
# Keep the user-network subnet aligned with the kernel's fixed test address.
# The bridge listens only on loopback unless KERNEL_QEMU_SHELL_HTTP_ADDRESS
# says otherwise, so the demo is not exposed on the LAN.
. "$REPO_ROOT/scripts/vcpu_lease.sh"
QEMU_SMP="${KERNEL_QEMU_SHELL_SMP:-$TAKIBI_QEMU_SMP}"
resource_lease_vcpu_acquire "$QEMU_SMP"
# GitHub issue #1906: stamp the launch after the lease, so the console's
# "after launch" figures time the guest, not the vCPU queue.
QEMU_LAUNCH_NS="$(date +%s%N)"
if [ -n "${TAKIBI_LOAD_BOOT_DIR:-}" ]; then
    . "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
    ELF="$(kernel_elf_snapshot_for_load "$ELF" "$TAKIBI_LOAD_BOOT_DIR")"
fi
QEMU_COMMAND=(
    # GitHub issue #2656: interactive shells and the CPython/Debian canaries
    # use the host's date, while comparison lanes keep scripts/qemu.sh's fixed
    # default. A caller's -rtc wins in qemu.sh.
    "$REPO_ROOT/scripts/qemu.sh" -rtc base=utc -name debug-threads=on \
    -machine virt -cpu cortex-a76 -smp "$QEMU_SMP" -m 1024 -display none -monitor none \
    -qmp "unix:$QMP_SOCKET,server=on,wait=off" \
    -chardev "socket,id=debug_uart,host=127.0.0.1,port=$QEMU_SERIAL_PORT,server=on,wait=off" \
    -serial chardev:debug_uart \
    -drive "file=$SHELL_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -kernel "$ELF"
)
NETDEV=""
if [ "$USER_NETWORK" = 1 ]; then
    NETDEV="user,id=net0,ipv6=off,net=192.168.20.0/24,host=192.168.20.1"
elif [ "$SKIP_NETWORK" != 1 ]; then
    NETDEV="dgram,id=net0,local.type=inet,local.host=127.0.0.1,local.port=$NETDEV_QEMU_PORT,remote.type=inet,remote.host=127.0.0.1,remote.port=$NETDEV_PEER_PORT"
fi
if [ -n "$NETDEV" ]; then
    QEMU_COMMAND+=(
        -netdev "$NETDEV"
        -device "virtio-net-device,netdev=net0,mac=02:00:20:00:00:02,csum=off,guest_csum=off,gso=off,guest_tso4=off,guest_tso6=off,guest_ufo=off,guest_uso4=off,guest_uso6=off,mrg_rxbuf=off,ctrl_vq=off,mq=off,indirect_desc=off,event_idx=off"
    )
fi

# GitHub issue #2367: QEMU's own log options (-d, -dfilter, -D), for a runner
# that reads the guest's syscalls from outside the kernel.
read -r -a QEMU_LOG_OPTIONS <<<"${KERNEL_QEMU_SHELL_LOG_OPTIONS:-}"
QEMU_COMMAND+=("${QEMU_LOG_OPTIONS[@]}")

export KERNEL_SHELL_PLATFORM=qemu
export KERNEL_SHELL_LAUNCH_NS="$QEMU_LAUNCH_NS"
export KERNEL_SHELL_QMP_SOCKET="$QMP_SOCKET"
export KERNEL_SHELL_TRANSCRIPT="$TRANSCRIPT"
if [ "${KERNEL_QEMU_SHELL_MEASURE_ONLY:-0}" = 1 ]; then
    export KERNEL_SHELL_MEASURE_ONLY=1
fi
HTTP_BRIDGE_PID=""
if [ "$SKIP_NETWORK" != 1 ]; then
    python3 -u "$REPO_ROOT/scripts/kernel_http_bridge.py" \
        "$NETDEV_QEMU_PORT" "$NETDEV_PEER_PORT" "$HTTP_PORT" "$HTTP_ADDRESS" \
        >"$HTTP_BRIDGE_LOG" 2>&1 &
    HTTP_BRIDGE_PID=$!
fi
"${QEMU_COMMAND[@]}" &
QEMU_PID=$!
export KERNEL_SHELL_BACKEND_PID="$QEMU_PID"
# GitHub issue #2004: the same per-vCPU host record run_kernel_qemutest.sh
# keeps (#1946), in the directory the failure archive copies. It never decides
# a verdict and ends by itself when QEMU exits.
nice -n 19 python3 "$REPO_ROOT/scripts/qemu_vcpu_schedstat.py" "$QEMU_PID" \
    "$ARTIFACT_DIR/vcpu-schedstat.log" --interval 0.2 &
SCHEDSTAT_PID=$!
cleanup() {
    kill "$SCHEDSTAT_PID" 2>/dev/null || true
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    if [ -n "$QMP_SHORT_DIR" ]; then rm -rf "$QMP_SHORT_DIR"; fi
    if [ -n "$HTTP_BRIDGE_PID" ]; then
        kill "$HTTP_BRIDGE_PID" 2>/dev/null || true
        wait "$HTTP_BRIDGE_PID" 2>/dev/null || true
    fi
}
# GitHub issue #877: a failing run's capture -- UART log, gdb log, verdict --
# was overwritten by the next run before anyone read it. Snapshot it on any
# nonzero exit, after cleanup has stopped everything that writes into it.
cleanup_and_archive() {
    local status=$?
    cleanup
    # GitHub issue #1033: QEMU is stopped, so the host's e2fsprogs judge the
    # disk the guest wrote. kernelsh-qemu sets the report-only mode: a person
    # may quit the console while a write is in flight.
    if [ "$status" -eq 0 ]; then
        local postcheck_mode=()
        if [ "${TAKIBI_EXT2_POSTCHECK:-}" = report-only ]; then
            postcheck_mode=(--report-only)
        fi
        python3 "$REPO_ROOT/scripts/ext2_postcheck.py" \
            --label "kernel-shell-qemu" --image "$SHELL_EXT2_IMAGE" \
            --out "$ARTIFACT_DIR" --uart-log "$TRANSCRIPT" \
            "${postcheck_mode[@]}" || status=$?
    fi
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="kernel-shell-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-shell-qemu-failures" "exit status $status" || true
    fi
    # exit, not return: an EXIT trap's return leaves the script's status as
    # it was, and a postcheck failure has to become the status.
    exit "$status"
}
trap cleanup_and_archive EXIT
trap 'cleanup; exit 130' INT TERM HUP

# The wrapper keeps the complete UART stream in the terminal and reports the
# first explicit ash readiness marker without adding a second TCP consumer.
python3 "$REPO_ROOT/scripts/run_kernel_shell_console.py" \
    "socket://127.0.0.1:$QEMU_SERIAL_PORT" 115200
