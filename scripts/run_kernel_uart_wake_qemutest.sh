#!/usr/bin/env bash
# qemu-tick-window: progress its guest-tick-bounded stages are gdb_progress slices with a gdb-stage-span (#1876)
# GitHub issue #546: a byte that arrives while a terminal read is on its way
# to sleep must still reach the reader. The boot is the ash lane's, and so is
# the network peer. What differs is the UART: instead of the ash driver, a gdb
# script types one command into the shell a byte at a time, each byte sent
# while a breakpoint holds the guest inside the read's window. The reasoning
# is in scripts/kernel_uart_wake_check.py.
# Its peer suite reboots with a generated lockless NetRx control for issue
# #587, using the same ports sequentially.
set -euo pipefail

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ELF="${KERNEL_QEMU_UART_WAKE_ELF:-$REPO_ROOT/kernel/build/qemu/kernel.elf}"
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" "uart-wake kernel" || exit 1
EXT2_IMAGE="$REPO_ROOT/kernel/build/user/ext2.img"
ARTIFACT_DIR="${KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-uart-wake-qemu}"
QEMU_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
SERIAL_PORT="${KERNEL_QEMU_UART_WAKE_SERIAL_PORT:-18709}"
GDB_PORT="${KERNEL_QEMU_UART_WAKE_GDB_PORT:-18710}"
NETDEV_LOCAL_PORT="${KERNEL_QEMU_UART_WAKE_NETDEV_LOCAL_PORT:-18711}"
NETDEV_REMOTE_PORT="${KERNEL_QEMU_UART_WAKE_NETDEV_REMOTE_PORT:-18712}"
# shell: the #546 window on the reader's own CPU. peer: the #547 window with
# the reader on the secondary CPU and the RX interrupt on CPU0.
MODE="${KERNEL_QEMU_UART_WAKE_MODE:-shell}"
if [ "$MODE" = peer-suite ]; then
    CONTROL_ELF="${KERNEL_QEMU_UART_WAKE_CONTROL_ELF:-}"
    if [ -z "$CONTROL_ELF" ]; then
        echo "error: peer-suite requires KERNEL_QEMU_UART_WAKE_CONTROL_ELF" >&2
        exit 1
    fi
    KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR="$ARTIFACT_DIR/locked" \
    KERNEL_QEMU_UART_WAKE_MODE=peer \
    KERNEL_QEMU_UART_WAKE_ELF="$REPO_ROOT/kernel/build/qemu/kernel.elf" \
        "$REPO_ROOT/scripts/run_kernel_uart_wake_qemutest.sh"
    KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR="$ARTIFACT_DIR/lockless-control" \
    KERNEL_QEMU_UART_WAKE_MODE=peer-net-control \
    KERNEL_QEMU_UART_WAKE_ELF="$CONTROL_ELF" \
        "$REPO_ROOT/scripts/run_kernel_uart_wake_qemutest.sh"
    scalar_status=0
    UART_WAKE_SCALAR_CONTROL=canonical \
    KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR="$ARTIFACT_DIR/scalar-control" \
    KERNEL_QEMU_UART_WAKE_MODE=shell \
    KERNEL_QEMU_UART_WAKE_ELF="$REPO_ROOT/kernel/build/qemu/kernel.elf" \
        "$REPO_ROOT/scripts/run_kernel_uart_wake_qemutest.sh" \
        >"$ARTIFACT_DIR/scalar-control.log" 2>&1 || scalar_status=$?
    if [ "$scalar_status" -eq 0 ] || ! grep -q \
            'queued scalar UART byte was not returned before a later input byte' \
            "$ARTIFACT_DIR/scalar-control.log"; then
        echo "FAIL kernel/qemu scalar UART: canonical negative control did not fail as expected" >&2
        cat "$ARTIFACT_DIR/scalar-control.log" >&2
        exit 1
    fi
    echo "PASS kernel/qemu scalar UART: canonical negative control failed with the queued-byte diagnosis"
    exit 0
fi
INIT_LISTENER="$ARTIFACT_DIR/init.listener"
NETWORK_READY="$ARTIFACT_DIR/network.ready"
VERDICT="$ARTIFACT_DIR/verdict"

if [ ! -f "$EXT2_IMAGE" ]; then
    echo "error: kernel build products are missing" >&2
    exit 1
fi
if ! command -v gdb-multiarch >/dev/null 2>&1; then
    echo "error: gdb-multiarch is required for kernelcheck-uart-wake-qemu" >&2
    exit 1
fi

mkdir -p "$ARTIFACT_DIR"
rm -f "$INIT_LISTENER" "$NETWORK_READY" "$VERDICT"
rm -f "$ARTIFACT_DIR"/uart.log.await-*.jsonl
cp "$EXT2_IMAGE" "$QEMU_EXT2_IMAGE"

. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports SERIAL_PORT GDB_PORT NETDEV_LOCAL_PORT NETDEV_REMOTE_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu uart-wake" \
    "tcp:$SERIAL_PORT" "tcp:$GDB_PORT" "udp:$NETDEV_LOCAL_PORT" "udp:$NETDEV_REMOTE_PORT" || exit 1

QEMU_PID=""
PEER_PID=""
cleanup() {
    if [ -n "$QEMU_PID" ]; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
    fi
    if [ -n "$PEER_PID" ]; then
        kill "$PEER_PID" 2>/dev/null || true
        wait "$PEER_PID" 2>/dev/null || true
    fi
}
# GitHub issue #877: a failing run's capture -- UART log, gdb log, verdict --
# was overwritten by the next run before anyone read it. Snapshot it on any
# nonzero exit, after cleanup has stopped everything that writes into it.
cleanup_and_archive() {
    local status=$?
    cleanup
    # The canonical scalar control is meant to fail; its parent judges it
    # and archives nothing unless it passed (#877).
    if [ "$status" -ne 0 ] && [ -z "${UART_WAKE_SCALAR_CONTROL:-}" ]; then
        KERNEL_QEMU_LABEL="kernel-uart-wake-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-uart-wake-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap cleanup_and_archive EXIT
trap 'cleanup; exit 130' INT TERM HUP

. "$REPO_ROOT/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" \
    -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 -display none -monitor none \
    -serial "tcp:127.0.0.1:$SERIAL_PORT,server=on,wait=on" \
    -gdb "tcp:127.0.0.1:$GDB_PORT" \
    -drive "file=$QEMU_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -netdev "dgram,id=net0,local.type=inet,local.host=127.0.0.1,local.port=$NETDEV_LOCAL_PORT,remote.type=inet,remote.host=127.0.0.1,remote.port=$NETDEV_REMOTE_PORT" \
    -device virtio-net-device,netdev=net0,mac=02:00:20:00:00:02,csum=off,guest_csum=off,gso=off,guest_tso4=off,guest_tso6=off,guest_ufo=off,guest_uso4=off,guest_uso6=off,mrg_rxbuf=off,ctrl_vq=off,mq=off,indirect_desc=off,event_idx=off \
    -kernel "$ELF" >"$ARTIFACT_DIR/qemu.log" 2>&1 &
QEMU_PID=$!

python3 -u "$REPO_ROOT/scripts/kernel_net_test.py" "$NETDEV_LOCAL_PORT" "$NETDEV_REMOTE_PORT" --fast \
    --init-ready-file "$INIT_LISTENER" \
    --uart-progress-file "$ARTIFACT_DIR/uart.log" \
    --network-ready-file "$NETWORK_READY" \
    >"$ARTIFACT_DIR/net-peer.log" 2>&1 &
PEER_PID=$!

# Bounded from outside: a gdb stuck in `continue` otherwise holds the lane,
# and every aggregate behind it, for good. Far above every step's own budget,
# so reaching it means the check hung rather than ran slowly.
GDB_CHECK_TIMEOUT=$(( ${KERNEL_QEMU_TIMEOUT:-120} * 6 ))
UART_WAKE_SERIAL_PORT="$SERIAL_PORT" UART_WAKE_GDB_PORT="$GDB_PORT" \
UART_WAKE_UART_LOG="$ARTIFACT_DIR/uart.log" UART_WAKE_VERDICT="$VERDICT" \
UART_WAKE_METADATA="$REPO_ROOT/_build/kernel-debug-metadata.json" \
UART_WAKE_INIT_LISTENER="$INIT_LISTENER" UART_WAKE_NETWORK_READY="$NETWORK_READY" \
UART_WAKE_BOOT_TIMEOUT="${KERNEL_QEMU_TIMEOUT:-120}" UART_WAKE_MODE="$MODE" \
GDB_BATCH_TIMEOUT="$GDB_CHECK_TIMEOUT" \
    timeout "$GDB_CHECK_TIMEOUT" \
    gdb-multiarch -q -batch "$ELF" -x "$REPO_ROOT/scripts/kernel_uart_wake_check.py" \
    >"$ARTIFACT_DIR/gdb.log" 2>&1 || true

if [ ! -f "$VERDICT" ]; then
    echo "FAIL kernel/qemu uart-wake: the gdb check wrote no verdict; see $ARTIFACT_DIR/gdb.log" >&2
    exit 1
fi
cat "$VERDICT"
grep -q '^PASS ' "$VERDICT"
# GitHub issue #1033: the guest wrote this disk; stop QEMU so nothing is
# mid-write, then judge it with the host's e2fsprogs.
cleanup
python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "kernel/qemu uart-wake-$MODE" \
    --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_DIR" --uart-log "$ARTIFACT_DIR/uart.log"
