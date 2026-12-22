#!/usr/bin/env bash
# qemu-tick-window: host-ceiling verdict from UART lines or breakpoints under a host ceiling, no guest-tick count (#1876)
# GitHub issue #377 regression: the exception-entry stack guard.
#
# Every kernel stack in this image is the upper half of a 32K-aligned 32K
# region, so bit 14 of an address says which half it is in.  The generated
# exception entry tests that bit after allocating its frame.  This test
# makes the test fire, deterministically, and checks the two properties the
# guard exists for:
#
#   1. the overflow is REPORTED, naming which stack it fell out of, and
#   2. the report does not run on the stack that just overflowed.
#
# Each case injects one GDB write at its exception entry: a timer IRQ or an
# EL0 synchronous exception. SP is moved just above the boot stack's bottom
# and PC is sent back to the entry symbol, so the guard sees a stack pointer
# that cannot hold its frame. Nothing about the kernel image is modified.
set -euo pipefail

if [ "$#" -eq 0 ]; then
    "$0" irq
    "$0" sync
    exit 0
fi
case "$1" in
    irq) ENTRY=el1_current_irq_entry ;;
    sync) ENTRY=el0_sync_entry ;;
    *) echo "error: unknown stack-overflow case: $1" >&2; exit 2 ;;
esac

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success -- a CI failure once reported exit 74 and not one line saying
# which command produced it. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ELF="$REPO_ROOT/kernel/build/qemu/kernel.elf"
# shellcheck source=scripts/kernel_elf_freshness.sh
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" || exit 1
ARTIFACT_DIR="${KERNEL_QEMU_STACK_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-stack-overflow-qemu}"
if [ "$1" = sync ]; then ARTIFACT_DIR="$ARTIFACT_DIR/sync"; fi
GDB_PORT="${KERNEL_QEMU_STACK_GDB_PORT:-18677}"
UART_LOG="$ARTIFACT_DIR/uart.log"
mkdir -p "$ARTIFACT_DIR"
# The root filesystem is the virtio disk; the kernel carries no copy of the
# image to fall back to.
QEMU_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
cp "$REPO_ROOT/kernel/build/user/ext2.img" "$QEMU_EXT2_IMAGE"
: >"$UART_LOG"

# GitHub issue #407: see scripts/qemu_port_guard.py. Refuse to start if
# somebody already owns this lane's ports, and say that rather than
# reporting a kernel that was never asked anything.
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports GDB_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu stack-overflow" \
    "tcp:$GDB_PORT" || exit 1
if ! command -v gdb-multiarch >/dev/null 2>&1; then
    echo "error: gdb-multiarch is required for kernelcheck-stack-overflow-qemu" >&2
    exit 1
fi

. "$REPO_ROOT/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 \
    -display none -monitor none -serial "file:$UART_LOG" \
    -drive "file=$QEMU_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -S -gdb "tcp::$GDB_PORT" -kernel "$ELF" >"$ARTIFACT_DIR/qemu.log" 2>&1 &
qemu_pid=$!
cleanup() {
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
}
# GitHub issue #877: a failing run's capture -- UART log, gdb log, verdict --
# was overwritten by the next run before anyone read it. Snapshot it on any
# nonzero exit, after cleanup has stopped everything that writes into it.
cleanup_and_archive() {
    local status=$?
    cleanup
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="kernel-stack-overflow-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-stack-overflow-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap cleanup_and_archive EXIT
trap 'cleanup; exit 130' INT TERM HUP

. "$REPO_ROOT/scripts/gdb_bound.sh"
armed=false
for _ in $(seq 1 50); do
    gdb_status=0
    timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" \
            -ex "target remote :$GDB_PORT" \
            -ex "break *$ENTRY" \
            -ex "continue" \
            -ex "set \$sp = (unsigned long)&boot_stack_bottom + 16" \
            -ex "set \$pc = $ENTRY" \
            -ex "delete 1" \
            -ex "detach" >"$ARTIFACT_DIR/arm-gdb.log" 2>&1 || gdb_status=$?
    if [ "$gdb_status" -eq 0 ]; then
        armed=true
        break
    fi
    # GitHub issue #1832: gdb detached on its way out, so the guest now runs
    # and a retry would attach past the breakpoint.
    if gdb_bound_expired "kernel/qemu stack-overflow" "$gdb_status" \
            "${GDB_BATCH_TIMEOUT:-600}" "$ARTIFACT_DIR/arm-gdb.log" "$UART_LOG"; then
        exit 1
    fi
    sleep 0.1
done
if [ "$armed" != true ]; then
    echo "FAIL kernel/qemu stack-overflow: GDB could not arm the injection" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
    exit 1
fi

# GitHub issue #1415: the wait for the overflow line is a no-progress budget
# (10 s without the UART log growing, capped at 180 s), as #1365 made the FDT
# boots wait: a guest still printing under host load is late, not stopped.
# GitHub issue #666 still records the arrival against 10 s.
overflow_wait_started=$(date +%s.%N)
overflow_arrived=
overflow_wait_note=
if overflow_wait_note=$(python3 "$REPO_ROOT/scripts/await_log_line.py" \
        --log "$UART_LOG" --pattern 'kernel stack: OVERFLOW at exception entry' \
        --quiet 10 --cap 180); then
    overflow_arrived=--arrived
fi
python3 "$REPO_ROOT/scripts/await_timing.py" \
    --path "$ARTIFACT_DIR/await-overflow.jsonl" \
    --label "kernel/qemu stack-overflow" \
    --origin "GDB release of the injected entry" \
    --name "overflow line" --timeout 10 \
    --started "$overflow_wait_started" --ended "$(date +%s.%N)" \
    $overflow_arrived || true

if ! grep -Eq '^kernel stack: OVERFLOW at exception entry \(issue #377\) sp=[0-9]+ below the boot stack$' \
        "$UART_LOG"; then
    if [ -z "$overflow_arrived" ]; then
        echo "FAIL kernel/qemu stack-overflow: the entry guard's report did not arrive ($overflow_wait_note)" >&2
    else
        echo "FAIL kernel/qemu stack-overflow: expected the entry guard's report" >&2
    fi
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# The kernel is parked in the handler.  The acceptance criterion that a
# report cannot be trusted if written using the stack it is about is only
# met if SP is now inside the dedicated overflow stack -- so read it back
# rather than assuming the generated code did what it was asked.
timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" \
    -ex "target remote :$GDB_PORT" \
    -ex "interrupt" \
    -ex "printf \"parked-sp %llu %llu %llu\\n\", (unsigned long long)\$sp, (unsigned long long)&overflow_stack_bottom, (unsigned long long)&overflow_stack_top" \
    >"$ARTIFACT_DIR/parked-gdb.log" 2>&1 || true
read -r _ parked_sp overflow_bottom overflow_top < <(grep '^parked-sp ' "$ARTIFACT_DIR/parked-gdb.log" | tail -1)
if [ -z "${parked_sp:-}" ]; then
    echo "FAIL kernel/qemu stack-overflow: could not read the parked stack pointer" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/parked-gdb.log" >&2 || true
    exit 1
fi
if [ "$parked_sp" -le "$overflow_bottom" ] || [ "$parked_sp" -gt "$overflow_top" ]; then
    echo "FAIL kernel/qemu stack-overflow: the handler ran on $parked_sp, outside the overflow stack ($overflow_bottom, $overflow_top]" >&2
    exit 1
fi

# GitHub issue #1033: the guest wrote this disk; stop QEMU so nothing is
# mid-write, then judge it with the host's e2fsprogs.
cleanup
python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "kernel/qemu stack-overflow-$1" \
    --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_DIR" --uart-log "$UART_LOG"
echo "PASS kernel/qemu stack-overflow ($1): entry guard reported the overflowed stack, from a stack of its own"
