#!/usr/bin/env bash
# qemu-tick-window: progress its guest-tick-bounded stages are gdb_progress slices with a gdb-stage-span (#1876)
# /bin/affinity, watched from outside the kernel. The boot and network peer
# are the ash lane's. A gdb script types /bin/affinity into the first
# interactive shell, and which script it is depends on the mode:
#
#   gate (default)  Affinity-preserving dispatch (#1330): CPU 1 dispatches
#                   parent_progress, runs its handler, and dispatches getcpu
#                   again without a special core-0 reroute.
#   reap            GitHub issue #571's wait4 window. gdb stops CPU0 between
#                   wait4's two walks of its child list and lets only CPU1
#                   run, which is the interleaving that used to answer ECHILD
#                   for a collectable child.
#   rollover        GitHub issues #1738, #1737. gdb rolls the ASIDs over in
#                   the switches of a boot: no installed number may be in use
#                   on another core, and no switch may stop the kernel.
#   exec-enomem     Force one real exec argv allocation to fail on each of
#                   CPU 0 and CPU 1; EL0 must observe ENOMEM and retry.
#   starve          GitHub issue #572's negative control. gdb makes the
#                   next-ready walks pass over one busy-pair worker for a
#                   second of its wait; the pair's verdict must say STARVED,
#                   for a wait past its tick bound. No command is typed.
#
# One runner because the scaffolding -- the boot, the network peer, the
# command typed into the shell -- is the same for both, and only what gdb
# does with the stopped machine differs. The reasoning for each lives in its
# own check script.
set -euo pipefail

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${KERNEL_QEMU_AFFINITY_GDB_MODE:-gate}"
DEFAULT_ELF="$REPO_ROOT/kernel/build/qemu/kernel.elf"
if [ "$MODE" = exec-enomem ]; then
    DEFAULT_ELF="$REPO_ROOT/kernel/build/qemu/kernel-debug.elf"
fi
ELF="${KERNEL_QEMU_AFFINITY_GDB_ELF:-$DEFAULT_ELF}"
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" || exit 1
EXT2_IMAGE="$REPO_ROOT/kernel/build/user/ext2.img"
ARTIFACT_DIR="${KERNEL_QEMU_AFFINITY_GDB_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-affinity-gdb-qemu}"
QEMU_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
SERIAL_PORT="${KERNEL_QEMU_AFFINITY_GDB_SERIAL_PORT:-18717}"
GDB_PORT="${KERNEL_QEMU_AFFINITY_GDB_GDB_PORT:-18718}"
NETDEV_LOCAL_PORT="${KERNEL_QEMU_AFFINITY_GDB_NETDEV_LOCAL_PORT:-18719}"
NETDEV_REMOTE_PORT="${KERNEL_QEMU_AFFINITY_GDB_NETDEV_REMOTE_PORT:-18720}"
case "$MODE" in
    gate) CHECK_SCRIPT="$REPO_ROOT/scripts/kernel_affinity_gdb_check.py" ;;
    reap) CHECK_SCRIPT="$REPO_ROOT/scripts/kernel_affinity_reap_check.py" ;;
    rollover) CHECK_SCRIPT="$REPO_ROOT/scripts/kernel_rollover_gdb_check.py" ;;
    exec-enomem) CHECK_SCRIPT="$REPO_ROOT/scripts/kernel_exec_enomem_check.py" ;;
    starve) CHECK_SCRIPT="$REPO_ROOT/scripts/kernel_starve_gdb_check.py" ;;
    *)
        echo "error: KERNEL_QEMU_AFFINITY_GDB_MODE must be gate, reap, rollover, exec-enomem or starve, not '$MODE'" >&2
        exit 1
        ;;
esac
INIT_LISTENER="$ARTIFACT_DIR/init.listener"
NETWORK_READY="$ARTIFACT_DIR/network.ready"
VERDICT="$ARTIFACT_DIR/verdict"

if [ ! -f "$EXT2_IMAGE" ]; then
    echo "error: kernel build products are missing" >&2
    exit 1
fi
if ! command -v gdb-multiarch >/dev/null 2>&1; then
    echo "error: gdb-multiarch is required for kernelcheck-affinity-gdb-qemu" >&2
    exit 1
fi

mkdir -p "$ARTIFACT_DIR"
rm -f "$INIT_LISTENER" "$NETWORK_READY" "$VERDICT"
rm -f "$ARTIFACT_DIR"/uart.log.await-*.jsonl
cp "$EXT2_IMAGE" "$QEMU_EXT2_IMAGE"

. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports SERIAL_PORT GDB_PORT NETDEV_LOCAL_PORT NETDEV_REMOTE_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu affinity-$MODE" \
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
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="kernel-affinity-gdb-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-affinity-gdb-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap cleanup_and_archive EXIT
trap 'cleanup; exit 130' INT TERM HUP

. "$REPO_ROOT/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
# GitHub issue #2752: the rollover and starve checks stop the boot, so the
# guest stands at its reset until gdb resumes it. The other modes attach after
# the shell's prompt and need it running.
QEMU_HELD=()
case "$MODE" in rollover|starve) QEMU_HELD=(-S) ;; esac
"$REPO_ROOT/scripts/qemu.sh" \
    "${QEMU_HELD[@]}" \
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

AFFINITY_GDB_SERIAL_PORT="$SERIAL_PORT" AFFINITY_GDB_GDB_PORT="$GDB_PORT" \
AFFINITY_GDB_UART_LOG="$ARTIFACT_DIR/uart.log" AFFINITY_GDB_VERDICT="$VERDICT" \
AFFINITY_GDB_INIT_LISTENER="$INIT_LISTENER" AFFINITY_GDB_NETWORK_READY="$NETWORK_READY" \
AFFINITY_GDB_BOOT_TIMEOUT="${KERNEL_QEMU_TIMEOUT:-120}" \
GDB_BATCH_TIMEOUT="${GDB_BATCH_TIMEOUT:-600}" \
    timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" -x "$CHECK_SCRIPT" \
    >"$ARTIFACT_DIR/gdb.log" 2>&1 || true

if [ ! -f "$VERDICT" ]; then
    echo "FAIL kernel/qemu affinity-$MODE: the gdb check wrote no verdict; see $ARTIFACT_DIR/gdb.log" >&2
    exit 1
fi
cat "$VERDICT"
grep -q '^PASS ' "$VERDICT"
# GitHub issue #1033: the guest wrote this disk; stop QEMU so nothing is
# mid-write, then judge it with the host's e2fsprogs.
cleanup
python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "kernel/qemu affinity-$MODE" \
    --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_DIR" --uart-log "$ARTIFACT_DIR/uart.log"
