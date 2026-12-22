#!/usr/bin/env bash
# qemu-tick-window: host-ceiling verdict from UART lines or breakpoints under a host ceiling, no guest-tick count (#1876)
# Runs the read-only gdb helpers that kernel/README.md documents against a
# live QEMU debug kernel, so a helper that has drifted from the kernel's
# layout fails here instead of at the moment someone needs it.
# scripts/kernel_page_allocator.gdb went stale this way twice (a renamed
# global, then the #744 metadata move) without any lane noticing.
set -euo pipefail

ELF="${KERNEL_GDB_HELPERS_ELF:-kernel/build/qemu/kernel-debug.elf}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACT_DIR="${KERNEL_GDB_HELPERS_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-gdb-helpers-qemu}"
mkdir -p "$ARTIFACT_DIR"
# A socket private to this run, not a TCP port: a fixed port is shared by every
# worktree on the host, so gdb could attach to, and kill, another run's guest.
# Under mktemp because a worktree's own path can exceed the 107-byte limit.
SOCKET_DIR="$(mktemp -d)"
GDB_SOCKET="$SOCKET_DIR/gdb.sock"
trap 'rm -r "$SOCKET_DIR"' EXIT

. "$REPO_ROOT/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" \
    -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 -display none -monitor none \
    -serial "file:$ARTIFACT_DIR/serial.log" \
    -gdb "unix:$GDB_SOCKET,server=on,wait=off" -S \
    -kernel "$ELF" >"$ARTIFACT_DIR/qemu.log" 2>&1 &
QEMU_PID=$!
# GitHub issue #877: a failing run's capture was overwritten by the next run
# before anyone read it. Snapshot it on any nonzero exit.
cleanup_and_archive() {
    local status=$?
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    rm -r "$SOCKET_DIR"
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="kernel-gdb-helpers-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-gdb-helpers-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap cleanup_and_archive EXIT

# QEMU binds the socket while it starts; until then it is late, not absent, and
# an exited QEMU is the failure.
while [ ! -S "$GDB_SOCKET" ]; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        echo "FAIL kernel/qemu gdb helpers: QEMU exited before opening its gdb socket" >&2
        cat "$ARTIFACT_DIR/qemu.log" >&2
        exit 1
    fi
    sleep 0.1
done
. "$REPO_ROOT/scripts/gdb_bound.sh"
status=0
timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" \
    -ex "target remote $GDB_SOCKET" \
    -ex "break page_allocator_timing_probe" \
    -ex "continue" \
    -ex "source scripts/kernel_page_allocator.gdb" \
    -ex "takibi-pages" \
    -ex "source scripts/kernel_boot_dtb.gdb" \
    -ex "takibi-dtb" \
    -ex "kill" >"$ARTIFACT_DIR/gdb.log" 2>&1 || status=$?

if grep -q "invariants: PASS" "$ARTIFACT_DIR/gdb.log" &&
        grep -q "dtb: .*magic=ok" "$ARTIFACT_DIR/gdb.log" &&
        ! grep -q "FAIL" "$ARTIFACT_DIR/gdb.log"; then
    echo "PASS kernel/qemu gdb helpers: takibi-pages validated the live allocator layout, takibi-dtb the boot DTB header"
    exit 0
fi
if gdb_bound_expired "kernel/qemu gdb helpers" "$status" \
        "${GDB_BATCH_TIMEOUT:-600}" "$ARTIFACT_DIR/gdb.log" "$ARTIFACT_DIR/serial.log"; then
    cat "$ARTIFACT_DIR/gdb.log" >&2
    exit 1
fi
echo "FAIL kernel/qemu gdb helpers: takibi-pages or takibi-dtb did not validate (gdb exit $status); see $ARTIFACT_DIR/gdb.log" >&2
cat "$ARTIFACT_DIR/gdb.log" >&2
exit 1
