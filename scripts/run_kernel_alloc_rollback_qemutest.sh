#!/usr/bin/env bash
# qemu-tick-window: host-ceiling verdict from UART lines or breakpoints under a host ceiling, no guest-tick count (#1876)
# GitHub issue #414: the rollback chain inside scheduled_process_alloc has
# never run. Every resource it acquires -- the pool record, the kernel stack
# run, the address-space root and its backing record, the image record, the
# fd context -- can fail, and each failure has to give back everything
# acquired before it. The arrays these replaced could not fail, so the whole
# chain is a failure mode the pooling introduced and nothing exercised.
#
# Reaching it honestly needs the discovered page allocator genuinely empty,
# which no probe does. This lane forces ONE acquisition to return its
# payload-free OutOfMemory variant from the debugger side, the way
# the other focused QEMU GDB runners and
# scripts/run_kernel_oops_qemutest.sh already poke kernel state without a
# kernel-side test switch. The Makefile runs it once per acquisition point;
# see scripts/kernel_alloc_rollback.gdb for where each point arms and how
# compiler-emitted return ABI metadata makes the return safe.
#
# The verdict is the kernel's own end-of-run accounting, not the injection:
#
#   - the physical-page exhaustion line proves
#     the injected failure was actually reached and reported.
#   - `resources: pooled per-process records back to the baseline` proves
#     the rollback gave back the process record, the address-space backing,
#     the image record and the fd context. A pool keeps its chunk page
#     whether or not the record inside it came back, so this is the line
#     that can see a leaked RECORD; the page line below cannot.
#   - `resources: pages=0` proves the stack run was parked and any acquired
#     root pages were freed rather than leaked.
#   - `resources: no double free` proves the rollback did not give anything
#     back twice, which is the other way a rollback chain fails.
#
# The boot itself is expected to survive: one process creation is refused,
# its caller reports, and the run continues. A view of that boot may
# legitimately differ from the normal lane's, which is why this lane checks
# the refused-process report and accounting lines rather than the view
# fixtures.
set -euo pipefail

check_mmap_noslot_verdict() {
    # The interactive shell's own output can end in CRLF.
    if grep -qxE 'mmap-noslot-retry-ok'$'\r''?' "$1"; then
        return 0
    fi
    echo "FAIL kernel/qemu alloc-rollback: mmap refusal and same-address retry not observed" >&2
    return 1
}

# Retained host transcripts exercise the same verdict without starting QEMU.
if [ "${1:-}" = --check-mmap-verdict ]; then
    if [ "$#" -ne 2 ]; then
        echo "usage: $0 --check-mmap-verdict UART_LOG" >&2
        exit 2
    fi
    check_mmap_noslot_verdict "$2" || exit 1
    exit 0
fi

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success -- a CI failure once reported exit 74 and not one line saying
# which command produced it. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ALLOC_ROLLBACK_POINT="${KERNEL_QEMU_ALLOC_ROLLBACK_POINT:-stack-run}"
case "$ALLOC_ROLLBACK_POINT" in
    process-record)
        ALLOC_ROLLBACK_POINT_ID=1
        ALLOC_ROLLBACK_VARIANT='ProcessPoolAlloc::OutOfMemory'
        ;;
    stack-run)
        ALLOC_ROLLBACK_POINT_ID=2
        ALLOC_ROLLBACK_VARIANT='PageAllocResult::OutOfMemory'
        ;;
    address-space-root)
        ALLOC_ROLLBACK_POINT_ID=3
        ALLOC_ROLLBACK_VARIANT='PageAllocResult::OutOfMemory'
        ;;
    image-record)
        ALLOC_ROLLBACK_POINT_ID=4
        ALLOC_ROLLBACK_VARIANT='bool false'
        ;;
    fd-context)
        ALLOC_ROLLBACK_POINT_ID=5
        ALLOC_ROLLBACK_VARIANT='bool false'
        ;;
    address-space-backing)
        # #672: the backing record's own allocation, inside
        # address_space_ensure_root (#693 step 5); since #1348 that is
        # address_space_backing_allocate, whose refusal has no payload.
        ALLOC_ROLLBACK_POINT_ID=6
        ALLOC_ROLLBACK_VARIANT='AddressSpaceFreshBacking::Unavailable'
        ;;
    cow-read)
        # #725: not part of the process chain. A read(2) into a shared
        # copy-on-write page whose private copy is refused.
        ALLOC_ROLLBACK_POINT_ID=7
        ALLOC_ROLLBACK_VARIANT='PageAllocResult::OutOfMemory'
        ;;
    mmap-noslot)
        # Opt-in only. The fixture runs as a fresh static EL0 process.
        ALLOC_ROLLBACK_POINT_ID=8
        ALLOC_ROLLBACK_VARIANT='AddressSpaceLeafTableSlotForPublish::NoSlot'
        ;;
    *)
        echo "error: unknown allocation rollback point '$ALLOC_ROLLBACK_POINT'" >&2
        echo 'expected process-record, stack-run, address-space-root, image-record, fd-context, address-space-backing, cow-read, or mmap-noslot' >&2
        exit 2
        ;;
esac
ELF="$REPO_ROOT/kernel/build/qemu/kernel-debug.elf"
# shellcheck source=scripts/kernel_elf_freshness.sh
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" || exit 1
DEBUG_METADATA="$REPO_ROOT/_build/kernel-debug-metadata.json"
ASH_DIR="$REPO_ROOT/kernel/tests/common/ash"
ASH_STDIN="$ASH_DIR/ash.stdin"
ARTIFACT_DIR="${KERNEL_QEMU_ALLOC_ROLLBACK_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-alloc-rollback-qemu}"
ARTIFACT_POINT_DIR="$ARTIFACT_DIR/$ALLOC_ROLLBACK_POINT"
UART_LOG="$ARTIFACT_POINT_DIR/uart.log"
UART_DRIVER_LOG="$ARTIFACT_POINT_DIR/uart-driver.log"
PEER_LOG="$ARTIFACT_POINT_DIR/net-peer.log"
INTERACTIVE_HTTPD_LISTENER="$ARTIFACT_POINT_DIR/interactive-httpd.listener"
# The boot-time HTTP listener, so the network peer waits for the server
# it is about to request from instead of racing the boot to it.
FOREGROUND_HTTPD_LISTENER="$ARTIFACT_POINT_DIR/foreground-httpd.listener"
INIT_LISTENER="$ARTIFACT_POINT_DIR/init.listener"
NETWORK_READY="$ARTIFACT_POINT_DIR/network.ready"
INTERACTIVE_HTTPD_READY="$ARTIFACT_POINT_DIR/interactive-httpd.ready"
INTERACTIVE_HTTPD_DONE="$ARTIFACT_POINT_DIR/interactive-httpd.done"
HTTPD_GUARD_FILE="$ARTIFACT_POINT_DIR/httpd-peer-guard.until"
EXT2_IMAGE="$REPO_ROOT/kernel/build/user/ext2.img"
QEMU_EXT2_IMAGE="$ARTIFACT_POINT_DIR/ext2.img"
# Every kernelcheck-*-qemu lane can run CONCURRENTLY (`make kernelcheck`
# builds with -j by default, see AGENTS.md), so these four numbers must not
# collide with any other lane's. The claims are spread across two places --
# a script's own defaults and the Makefile's `env KERNEL_..._PORT=` recipe
# overrides -- and this file originally took 18683-18686 because only the
# first place was checked: 18683-18685 are kernelcheck-qemu-debug's, set in
# the Makefile, and the collision surfaced as that lane's host peer timing
# out with no UART output, blaming a kernel that was never asked anything.
# scripts/check_qemu_lane_ports.py now reads BOTH places and fails the build
# on a duplicate protocol:port claim, so this comment is no longer the thing
# keeping them apart.
SERIAL_PORT="${KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT:-18689}"
GDB_PORT="${KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT:-18690}"
# GitHub issue #593: QMP, for the serial BREAK a requested DDB walk sends.
QMP_PORT="${KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT:-18699}"
TIMEOUT_SECS="${KERNEL_QEMU_ALLOC_ROLLBACK_TIMEOUT:-${KERNEL_QEMU_TIMEOUT:-90}}"
# GitHub issue #620: no-progress budget above, last-resort ceiling here, as
# in run_kernel_qemutest.sh.
# GitHub issue #1554: 0, the default, is no time ceiling (`timeout 0` sets no
# limit, and the peer and UART driver read 0 the same way). A guest slowed by
# host load is then bounded by its progress alone; MAX_BYTES bounds a runaway
# guest that keeps emitting without its stop marker, by output volume, which
# load does not change. Normal captures are 130-170 KB.
CEILING_SECS="${KERNEL_QEMU_CEILING:-0}"
MAX_BYTES="${KERNEL_QEMU_MAX_BYTES:-4194304}"
export KERNEL_QEMU_TIMEOUT="$TIMEOUT_SECS" KERNEL_QEMU_CEILING="$CEILING_SECS"
NETDEV_LOCAL_PORT="${KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT:-18691}"
NETDEV_REMOTE_PORT="${KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT:-18692}"
mkdir -p "$ARTIFACT_POINT_DIR"
POSTMORTEM_REQUEST="$ARTIFACT_POINT_DIR/postmortem.request"
rm -f "$INTERACTIVE_HTTPD_LISTENER" "$INTERACTIVE_HTTPD_READY" \
    "$INTERACTIVE_HTTPD_DONE" "$INIT_LISTENER" "$NETWORK_READY" "$FOREGROUND_HTTPD_LISTENER" \
    "$HTTPD_GUARD_FILE" "$POSTMORTEM_REQUEST" "$ARTIFACT_POINT_DIR/console-state.log"
cp "$EXT2_IMAGE" "$QEMU_EXT2_IMAGE"
exec 9>"$ARTIFACT_POINT_DIR/runner.lock"
if ! flock -n 9; then
    echo "FAIL kernel/qemu alloc-rollback: another runner already owns $ARTIFACT_POINT_DIR" >&2
    exit 1
fi
if [ "$ALLOC_ROLLBACK_POINT" = mmap-noslot ]; then
    llvm-mc-20 --triple=aarch64-none-elf --filetype=obj \
        "$REPO_ROOT/kernel/tests/mmap_noslot/entry.S" -o "$ARTIFACT_POINT_DIR/mmap-noslot.o"
    ld.lld-20 -pie --no-dynamic-linker -e _start "$ARTIFACT_POINT_DIR/mmap-noslot.o" \
        -o "$ARTIFACT_POINT_DIR/mmap-noslot.elf"
    (
        cd "$ARTIFACT_POINT_DIR"
        debugfs -w -R 'write mmap-noslot.elf /bin/mmap-noslot' ext2.img
        rm -f mmap-noslot.readback
        debugfs -R 'dump /bin/mmap-noslot mmap-noslot.readback' ext2.img
        cmp mmap-noslot.elf mmap-noslot.readback
    )
    # Keep the ordinary shell workload and add the test before it exits.
    ASH_STDIN="$ARTIFACT_POINT_DIR/ash.stdin"
    {
        sed '$d' "$ASH_DIR/ash.stdin"
        printf '%s\n' 'if /bin/mmap-noslot; then echo mmap-noslot-retry-ok; else echo mmap-noslot-status-$?; fi' exit
    } >"$ASH_STDIN"
fi
# GitHub issue #407: see scripts/qemu_port_guard.py. Refuse to start if
# somebody already owns this lane's ports, and say that rather than
# reporting a kernel that was never asked anything.
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports SERIAL_PORT GDB_PORT QMP_PORT NETDEV_LOCAL_PORT \
    NETDEV_REMOTE_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu alloc-rollback" \
    "tcp:$SERIAL_PORT" "tcp:$GDB_PORT" "tcp:$QMP_PORT" \
    "udp:$NETDEV_LOCAL_PORT" "udp:$NETDEV_REMOTE_PORT" || exit 1
if [ ! -f "$ELF" ]; then
    echo "error: kernel ELF not found: $ELF (run 'make kernelbuild-qemu-debug' first)" >&2
    exit 1
fi
if [ ! -f "$DEBUG_METADATA" ]; then
    echo "error: kernel debug metadata not found: $DEBUG_METADATA (run 'make kernelbuild-qemu-debug' first)" >&2
    exit 1
fi
if ! command -v gdb-multiarch >/dev/null 2>&1; then
    echo "error: gdb-multiarch is required for kernelcheck-alloc-rollback-qemu" >&2
    exit 1
fi

echo "[kernel/qemu alloc-rollback] booting kernel-debug.elf under QEMU+GDB"
. "$REPO_ROOT/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" \
    -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 -display none -monitor none \
    -qmp "tcp:127.0.0.1:$QMP_PORT,server=on,wait=off" \
    -chardev "socket,id=debug_uart,host=127.0.0.1,port=$SERIAL_PORT,server=on,wait=on" \
    -serial chardev:debug_uart \
    -drive "file=$QEMU_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -netdev "dgram,id=net0,local.type=inet,local.host=127.0.0.1,local.port=$NETDEV_LOCAL_PORT,remote.type=inet,remote.host=127.0.0.1,remote.port=$NETDEV_REMOTE_PORT" \
    -device virtio-net-device,netdev=net0,mac=02:00:20:00:00:02,csum=off,guest_csum=off,gso=off,guest_tso4=off,guest_tso6=off,guest_ufo=off,guest_uso4=off,guest_uso6=off,mrg_rxbuf=off,ctrl_vq=off,mq=off,indirect_desc=off,event_idx=off \
    -S -gdb "tcp::$GDB_PORT" \
    -kernel "$ELF" >"$ARTIFACT_POINT_DIR/qemu.log" 2>&1 &
QEMU_PID=$!
stop_qemu() {
    if [ -n "${QEMU_PID:-}" ]; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
        QEMU_PID=""
    fi
}
# GitHub issue #877: a failing run's capture -- UART log, gdb log, verdict --
# was overwritten by the next run before anyone read it. Snapshot it on any
# nonzero exit, after stop_qemu has stopped everything that writes into it.
cleanup_and_archive() {
    local status=$?
    stop_qemu
    if [ -n "${peer_pid:-}" ]; then
        kill "$peer_pid" 2>/dev/null || true
        wait "$peer_pid" 2>/dev/null || true
    fi
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="kernel-alloc-rollback-qemu" KERNEL_QEMU_ELF="${ELF:-unknown}" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-alloc-rollback-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap cleanup_and_archive EXIT
trap 'stop_qemu; exit 130' INT TERM HUP

# GitHub issue #1366: on a stall the driver stops the guest through a QMP-
# opened GDB stub before its serial BREAK and writes every CPU's PC/ELR/ESR/
# DAIF (scripts/kernel_cpu_state.gdb) and the console state to
# console-state.log; the BREAK's DDB walk (bt per CPU, sched, wait, ps) goes
# to ddb-postmortem.log. Both sit in the point directory the archive keeps.
#
# No --validate-ash here, unlike every other lane: one process creation in
# this boot is deliberately refused, so whichever fixture loses its process
# says so, and holding the shell transcript to the normal lane's fixture
# would fail this run for the thing it is testing. The driver still drives
# stdin and still stops on the accounting marker; what this lane asserts is
# the accounting, checked below.
#
# Start the UART driver now, before arming GDB: QEMU's serial chardev is
# `wait=on`, and -S leaves the vCPU halted until GDB's own `continue` below,
# so nothing would ever satisfy that wait if the driver only connected
# afterward -- the guest's very first UART write would block forever with
# no client attached. Starting the driver first (same relative order as
# scripts/run_kernel_qemutest.sh's normal lane) lets it connect immediately
# while the vCPU is still halted, then sit idle until GDB unhalts it.
python3 "$REPO_ROOT/scripts/run_kernel_uart_driver.py" \
    --port "socket://127.0.0.1:$SERIAL_PORT" --log "$UART_LOG" \
    --postmortem-log "$ARTIFACT_POINT_DIR/ddb-postmortem.log" \
    --stdin "$ASH_STDIN" --expected "$ASH_DIR/ash.expected" \
    --timeout "$TIMEOUT_SECS" --ceiling "$CEILING_SECS" --max-bytes "$MAX_BYTES" \
    --stop-marker 'resources: pages=0' \
    --interactive-httpd-listener-file "$INTERACTIVE_HTTPD_LISTENER" \
    --foreground-httpd-listener-file "$FOREGROUND_HTTPD_LISTENER" \
    --init-listener-file "$INIT_LISTENER" \
    --network-ready-file "$NETWORK_READY" \
    --interactive-httpd-ready-file "$INTERACTIVE_HTTPD_READY" \
    --interactive-httpd-done-file "$INTERACTIVE_HTTPD_DONE" \
    --qmp-port "$QMP_PORT" \
    --console-elf "$ELF" --console-log "$ARTIFACT_POINT_DIR/console-state.log" \
    --console-gdb-endpoint "localhost:$GDB_PORT" \
    --httpd-peer-guard-file "$HTTPD_GUARD_FILE" \
    --postmortem-request-file "$POSTMORTEM_REQUEST" \
    >"$UART_DRIVER_LOG" 2>&1 &
uart_driver_pid=$!

drive_peer() {
    echo "[kernel/qemu alloc-rollback] driving host-side network peer (ARP/ICMP/TCP)"
    timeout "$CEILING_SECS" python3 -u "$REPO_ROOT/scripts/kernel_net_test.py" \
        "$NETDEV_LOCAL_PORT" "$NETDEV_REMOTE_PORT" \
        --interactive-ready-file "$INTERACTIVE_HTTPD_LISTENER" \
        --daemon-ready-file "$FOREGROUND_HTTPD_LISTENER" \
        --init-ready-file "$INIT_LISTENER" \
        --uart-progress-file "$UART_LOG" \
        --network-ready-file "$NETWORK_READY" \
        --httpd-peer-guard-file "$HTTPD_GUARD_FILE" \
        --postmortem-request-file "$POSTMORTEM_REQUEST" \
        >"$PEER_LOG" 2>&1
}
peer_status=0
peer_pid=
if [ "$ALLOC_ROLLBACK_POINT" = mmap-noslot ]; then
    # This fixture runs from ash, after the peer has serviced boot networking.
    (status=0; drive_peer || status=$?; touch "$INTERACTIVE_HTTPD_DONE"; exit "$status") &
    peer_pid=$!
fi

# Arm the injection after the pooled-record baseline, select one acquisition
# point, then force-return its failure variant. GDB's batch command list ends
# and it detaches -- which resumes
# the guest, the same automatic behaviour the other GDB lanes rely on.
# Existing points detach during boot. The opt-in mmap point waits for ash.
#
# `target remote` is retried the same way and for the same reason as the
# other lanes: QEMU's gdbstub not listening yet is a genuine, short-lived
# race against its own startup. A connected session that did not reach both
# the helper and lane markers is a real failure of this lane, not a race, so
# it is not retried.
#
# GitHub issue #1832: gdb is bounded by the guest's progress, through the UART
# driver started above, and only as a last resort by host time. It used to run
# under TIMEOUT_SECS, the driver's budget for a SILENT guest, so a loaded host
# that took over 90 s to boot to the first breakpoint had its gdb killed.
. "$REPO_ROOT/scripts/gdb_bound.sh"
gdb_log="$ARTIFACT_POINT_DIR/arm-gdb.log"
gdb_bound="${GDB_BATCH_TIMEOUT:-600}"
armed=false
for _ in $(seq 1 50); do
    gdb_status=0
    timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" \
        -ex "target remote :$GDB_PORT" \
        -ex "source $REPO_ROOT/scripts/kernel_debug_metadata.gdb" \
        -ex "source $REPO_ROOT/scripts/alloc_rollback_callers.py" \
        -ex "takibi-debug-metadata $DEBUG_METADATA" \
        -ex "set \$alloc_rollback_point = $ALLOC_ROLLBACK_POINT_ID" \
        -x "$REPO_ROOT/scripts/kernel_alloc_rollback.gdb" \
        >"$gdb_log" 2>&1 &
    gdb_pid=$!
    while kill -0 "$gdb_pid" 2>/dev/null && kill -0 "$uart_driver_pid" 2>/dev/null; do
        sleep 0.1
    done
    if kill -0 "$gdb_pid" 2>/dev/null; then
        # The driver outlives the injection in every passing run.
        kill "$gdb_pid" 2>/dev/null || true
        wait "$gdb_pid" 2>/dev/null || true
        echo "FAIL kernel/qemu alloc-rollback: the UART driver ended before GDB reached the injection point (its budget for a silent guest is ${TIMEOUT_SECS}s)" >&2
        echo "  the guest's last UART line: $(tail -n 1 "$UART_LOG" 2>/dev/null | tr -d '\r')" >&2
        tail -n 20 "$UART_DRIVER_LOG" | sed 's/^/  driver: /' >&2 || true
        sed 's/^/  gdb: /' "$gdb_log" >&2 || true
        exit 1
    fi
    wait "$gdb_pid" || gdb_status=$?
    if gdb_bound_expired "kernel/qemu alloc-rollback" "$gdb_status" "$gdb_bound" \
            "$gdb_log" "$UART_LOG"; then
        exit 1
    fi
    if grep -q 'could not connect\|Connection refused' "$gdb_log"; then
        sleep 0.1
        continue
    fi
    # Every forced point now returns in registers; the indirect (x8) path
    # is covered by scripts/run_kernel_debug_return_abi_qemutest.sh.
    expected_return_abi=registers
    if grep -q "takibi-force-variant-return: $ALLOC_ROLLBACK_VARIANT via $expected_return_abi" "$gdb_log" &&
       grep -q "alloc-rollback: forced point=$ALLOC_ROLLBACK_POINT" "$gdb_log"; then
        if { [ "$ALLOC_ROLLBACK_POINT" != stack-run ] ||
             grep -qx 'alloc-rollback: stack prefix freed=6' "$gdb_log"; } &&
           { [ "$ALLOC_ROLLBACK_POINT" != mmap-noslot ] ||
             grep -qx 'alloc-rollback: mmap table and data frees reached before range rollback' "$gdb_log"; } &&
           { [ "$ALLOC_ROLLBACK_POINT" != address-space-backing ] ||
             grep -qx 'alloc-rollback: callers ok point=6' "$gdb_log"; }; then
            armed=true
        fi
    fi
    break
done
if [ "$armed" != true ]; then
    echo "FAIL kernel/qemu alloc-rollback: GDB never armed the injected allocation failure" >&2
    sed 's/^/  /' "$gdb_log" >&2 || true
    exit 1
fi

if [ -n "$peer_pid" ]; then
    wait "$peer_pid" || peer_status=$?
    peer_pid=
else
    drive_peer || peer_status=$?
fi
sed 's/^/  /' "$PEER_LOG"

touch "$INTERACTIVE_HTTPD_DONE"
uart_driver_status=0
wait "$uart_driver_pid" || uart_driver_status=$?
stop_qemu
# QEMU is stopped; the EXIT trap stays armed so a failing check below still
# archives the capture (#877).
trap - INT TERM HUP

sed 's/^/  /' "$UART_DRIVER_LOG"

if [ "$ALLOC_ROLLBACK_POINT" = cow-read ]; then
    # The refused copy is reported by the probe itself; nothing in the
    # process chain failed, so the process-table lines below do not apply.
    if ! grep -qF 'syscall subset: cow read: the private copy was refused, so EFAULT with the offset kept and the shared page intact; the retry delivered the same bytes' "$UART_LOG"; then
        echo "FAIL kernel/qemu alloc-rollback: read(2) did not handle the refused copy-on-write copy" >&2
        grep -F 'syscall subset: cow read:' "$UART_LOG" >&2 || true
        echo "artifacts: $ARTIFACT_POINT_DIR" >&2
        exit 1
    fi
elif [ "$ALLOC_ROLLBACK_POINT" = mmap-noslot ]; then
    check_mmap_noslot_verdict "$UART_LOG" || exit 1
elif ! grep -q '^resource exhausted: physical page allocator capacity=[0-9][0-9]*' "$UART_LOG"; then
    echo "FAIL kernel/qemu alloc-rollback: the kernel never reported the injected exhaustion" >&2
    echo "artifacts: $ARTIFACT_POINT_DIR" >&2
    exit 1
fi
if [ "$ALLOC_ROLLBACK_POINT" != cow-read ] && [ "$ALLOC_ROLLBACK_POINT" != mmap-noslot ] && ! grep -q '^process table: failed$' "$UART_LOG"; then
    echo "FAIL kernel/qemu alloc-rollback: process-table caller did not report the refused allocation at $ALLOC_ROLLBACK_POINT" >&2
    echo "artifacts: $ARTIFACT_POINT_DIR" >&2
    exit 1
fi
if ! grep -qF 'syscall subset: mmap prot+fd reject, clone invalid=EINVAL/exhausted=EAGAIN, sigaction signum+oldact ok' "$UART_LOG"; then
    echo "FAIL kernel/qemu alloc-rollback: clone exhaustion did not map to -EAGAIN" >&2
    echo "artifacts: $ARTIFACT_POINT_DIR" >&2
    exit 1
fi
missing=""
for line in \
    'resources: pooled per-process records back to the baseline' \
    'resources: pages=0' \
    'resources: no double free'; do
    if ! grep -qF "$line" "$UART_LOG"; then
        missing="$missing
  $line"
    fi
done
if [ -n "$missing" ]; then
    echo "FAIL kernel/qemu alloc-rollback: the rollback did not give everything back" >&2
    echo "missing from the end-of-run accounting:$missing" >&2
    grep -E '^resources:|^resource exhausted:|^process table: records MISSING' "$UART_LOG" >&2 || true
    echo "artifacts: $ARTIFACT_POINT_DIR" >&2
    exit 1
fi

# GitHub issue #1033: the guest wrote this disk; stop QEMU so nothing is
# mid-write, then judge it with the host's e2fsprogs.
stop_qemu
python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "kernel/qemu alloc-rollback-$ALLOC_ROLLBACK_POINT" \
    --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_POINT_DIR" --uart-log "$UART_LOG"
echo "PASS kernel/qemu alloc-rollback ($ALLOC_ROLLBACK_POINT): the caller reported the refusal and every record and page came back"
