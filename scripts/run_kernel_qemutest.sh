#!/usr/bin/env bash
# qemu-tick-window: parallel the SMP suite and the race-window lanes it hosts need real vCPU parallelism (#1876)
# Standalone-kernel QEMU/AArch64 integration runner (GitHub issue #237).
#
# Structurally mirrors scripts/run_kernel_hwtest_rpi5.sh's "one capture,
# several independent views" pattern (see that script's own header): a
# single boot's UART transcript is projected through every kernel/tests/
# common/views/*.filter plus qemu/views/*.filter are compared exactly
# against their matching *.expected files. Platform-specific files override
# common files with the same name. The boot allocator capacity is rendered
# from the ELF this runner loads, for both ordinary and debug builds. Unlike
# the RPi5 runner, this needs no SWD/reset/
# external-serial-device machinery at all -- QEMU's TCP serial chardev is
# opened by the same pyserial driver used for the RPi5 UART, so capture and
# ash input share one transport implementation.
#
# -m 1024 exercises the maintained full-memory configuration. The allocator
# sizes itself from QEMU's generated DTB; the separate 128 MiB lane proves a
# smaller machine does not inherit this runner's capacity.
#
# -netdev dgram + -device virtio-net-device (GitHub issue #237 M4): one
# UDP datagram == one raw Ethernet frame, the same private point-to-point
# transport examples/'s own scripts/run_qemutest.sh::run_virtio_test uses
# (no ARP/DHCP noise, unlike -netdev user). scripts/kernel_net_test.py is
# run against it concurrently as the host-side peer, driving ARP, ICMP,
# and the full TCP handshake/echo/close/reconnect sequence
# kernel_tcp_echo_check() waits for, followed by two raw-TCP HTTP GETs
# against the BusyBox daemon on port 8080. The HTTP requests verify the
# ext2-resident index.html body and exercise the daemon's dropped SYN-ACK
# and split-request fixtures, analogous to the RPi5 runner. Unlike that
# lane, this needs no physical NIC, cable, or raw-socket privileges. mac= is pinned
# to kernel/net/netconfig.tkb's OUR_MAC so the boot log's "link ready
# mac=..." line stays a fixed, exact-matchable string. The feature flags
# (csum=off, mrg_rxbuf=off, ...) match run_virtio_test's own list exactly.
set -euo pipefail

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success -- a CI failure once reported exit 74 and not one line saying
# which command produced it. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/kernel_views.sh
source "$REPO_ROOT/scripts/kernel_views.sh"
ELF="${KERNEL_QEMU_ELF:-$REPO_ROOT/kernel/build/qemu/kernel.elf}"
# shellcheck source=scripts/kernel_elf_freshness.sh
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" || exit 1
RUN_LABEL="kernel/${KERNEL_QEMU_LABEL:-qemu}"
VIEW_DIR="$REPO_ROOT/kernel/tests/qemu/views"
COMMON_VIEW_DIR="$REPO_ROOT/kernel/tests/common/views"
ASH_DIR="$REPO_ROOT/kernel/tests/common/ash"
ARTIFACT_DIR="${KERNEL_QEMU_HWTEST_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-hwtest-qemu}"
UART_LOG="$ARTIFACT_DIR/uart.log"
UART_TIMING_LOG="$ARTIFACT_DIR/uart-timing.log"
PEER_LOG="$ARTIFACT_DIR/net-peer.log"
INTERACTIVE_HTTPD_LISTENER="$ARTIFACT_DIR/interactive-httpd.listener"
# The boot-time HTTP listener, published by the UART driver when the guest
# announces it, so the network peer waits for it instead of racing the boot.
FOREGROUND_HTTPD_LISTENER="$ARTIFACT_DIR/foreground-httpd.listener"
INIT_LISTENER="$ARTIFACT_DIR/init.listener"
NETWORK_READY="$ARTIFACT_DIR/network.ready"
INTERACTIVE_HTTPD_READY="$ARTIFACT_DIR/interactive-httpd.ready"
INTERACTIVE_HTTPD_DONE="$ARTIFACT_DIR/interactive-httpd.done"
HTTPD_GUARD_FILE="$ARTIFACT_DIR/httpd-peer-guard.until"
POSTMORTEM_REQUEST="$ARTIFACT_DIR/postmortem.request"
# GitHub issue #1802: a reverted race-window run names its signature here
# and is stopped as soon as the line appears; the run still fails. Unset, the
# run is unchanged.
STOP_AT_SIGNATURE="${KERNEL_QEMU_STOP_AT_SIGNATURE:-}"
SIGNATURE_STOP_LINE="$ARTIFACT_DIR/signature-stop.line"
EXT2_IMAGE="$REPO_ROOT/kernel/build/user/ext2.img"
QEMU_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
SERIAL_PORT="${KERNEL_QEMU_SERIAL_PORT:-18673}"
# The monitor the UART driver asks for a serial BREAK through when this lane's
# guest stops without reaching the debugger (GitHub issues #509/#511). It is
# opened for every run of this lane, not only a failing one, because the moment
# it is needed is the moment nobody was watching.
QMP_PORT="${KERNEL_QEMU_QMP_PORT:-18674}"
# The UART driver and network peer below each enforce this bound. QEMU itself
# is deliberately started directly so QEMU_PID names the process that owns
# the lane's sockets; cleanup must wait for that process before a following
# invocation can safely reuse the fixed ports.
# GitHub issue #620: TIMEOUT_SECS is how long the guest, and each of the
# network peer's waits, may go without progress; CEILING_SECS is the last
# resort for a host that hangs outright. A single 90 s budget for the whole
# run failed guests that were only slow under a loaded host.
TIMEOUT_SECS="${KERNEL_QEMU_TIMEOUT:-90}"
# GitHub issue #1554: 0, the default, is no time ceiling (`timeout 0` sets no
# limit, and the peer and UART driver read 0 the same way). A guest slowed by
# host load is then bounded by its progress alone; MAX_BYTES bounds a runaway
# guest that keeps emitting without its stop marker, by output volume, which
# load does not change. Normal captures are 130-170 KB.
CEILING_SECS="${KERNEL_QEMU_CEILING:-0}"
MAX_BYTES="${KERNEL_QEMU_MAX_BYTES:-4194304}"
export KERNEL_QEMU_TIMEOUT="$TIMEOUT_SECS" KERNEL_QEMU_CEILING="$CEILING_SECS"
# Keep the maintained kernel lane away from the historical examples' QEMU
# datagram ports. A stale or concurrent legacy runner on 17771/17772 can
# otherwise consume frames and make unrelated kernel views fail.
NETDEV_LOCAL_PORT="${KERNEL_QEMU_NETDEV_LOCAL_PORT:-18671}"
NETDEV_REMOTE_PORT="${KERNEL_QEMU_NETDEV_REMOTE_PORT:-18672}"
mkdir -p "$ARTIFACT_DIR"
rm -f "$INTERACTIVE_HTTPD_LISTENER" "$INTERACTIVE_HTTPD_READY" \
    "$INTERACTIVE_HTTPD_DONE" "$HTTPD_GUARD_FILE" "$POSTMORTEM_REQUEST" \
    "$FOREGROUND_HTTPD_LISTENER" "$INIT_LISTENER" \
    "$NETWORK_READY" "$ARTIFACT_DIR/console-state.log" "$SIGNATURE_STOP_LINE"
cp "$EXT2_IMAGE" "$QEMU_EXT2_IMAGE"
# GitHub issue #1075: the #1034 equivalence rows cost every boot that runs
# them, so kernel/tests/ext2/init.sh runs them only when /lib/ext2-eq.enable
# exists (in /lib, which no ash listing shows).
# This runner is the one that compares them, and it plants the marker in its
# own copy of the disk; KERNEL_QEMU_EXT2_EQ=off (the race-window lanes, whose
# verdict is the window, not the disk) leaves it out and skips the compare.
EXT2_EQ="${KERNEL_QEMU_EXT2_EQ:-on}"
case "$EXT2_EQ" in
    on) debugfs -w -R 'write /dev/null /lib/ext2-eq.enable' "$QEMU_EXT2_IMAGE" >/dev/null 2>&1
        if ! debugfs -R 'stat /lib/ext2-eq.enable' "$QEMU_EXT2_IMAGE" 2>/dev/null | grep '^Inode:' >/dev/null; then
            echo "FAIL $RUN_LABEL: could not plant /lib/ext2-eq.enable on the guest's disk" >&2
            exit 1
        fi
        # GitHub issue #1021: row truncate_dind's doubly-indirect file. The
        # kernel cannot write one and the image lacks the free blocks for a
        # dense one, so a sparse fixture goes on this copy, /pad untouched.
        python3 "$REPO_ROOT/scripts/ext2_eq.py" fixture "$ARTIFACT_DIR/ext2-eq-dind"
        E2FSPROGS_FAKE_TIME=1700000000 debugfs -w \
            -R "write $ARTIFACT_DIR/ext2-eq-dind /lib/ext2-eq-dind" "$QEMU_EXT2_IMAGE" >/dev/null 2>&1
        if ! debugfs -R 'stat /lib/ext2-eq-dind' "$QEMU_EXT2_IMAGE" 2>/dev/null | grep '(DIND)' >/dev/null; then
            echo "FAIL $RUN_LABEL: could not plant the doubly-indirect /lib/ext2-eq-dind on the guest's disk" >&2
            exit 1
        fi
        # GitHub issue #2627: the symlink row's planted links.
        python3 "$REPO_ROOT/scripts/ext2_eq.py" fixture-links "$QEMU_EXT2_IMAGE"
        if ! debugfs -R 'stat /lib/eq/links/lf' "$QEMU_EXT2_IMAGE" 2>/dev/null | grep 'Type: symlink' >/dev/null; then
            echo "FAIL $RUN_LABEL: could not plant the /lib/eq/links symlinks on the guest's disk" >&2
            exit 1
        fi ;;
    off) ;;
    *) echo "error: KERNEL_QEMU_EXT2_EQ must be on or off, not '$EXT2_EQ'" >&2
       exit 1 ;;
esac
exec 9>"$ARTIFACT_DIR/runner.lock"
if ! flock -n 9; then
    echo "FAIL $RUN_LABEL: another QEMU runner already owns $ARTIFACT_DIR" >&2
    exit 1
fi
# Keep generated layout facts beside this capture, after taking its lock.
EXPECTED_VIEW_DIR="$ARTIFACT_DIR/expected-views"
mkdir -p "$EXPECTED_VIEW_DIR"
python3 "$REPO_ROOT/scripts/buildcheck_kernel_memory_map.py" \
    --qemu-boot-expected "$ELF" >"$EXPECTED_VIEW_DIR/boot.expected"
# GitHub issue #407: refuse to start if somebody already owns the ports
# this lane is about to use, and say so in those words. A peer that cannot
# bind used to surface as "no UART output captured -- kernel did not
# boot", which names the kernel for something it was never asked about.
# An orphan of THIS lane -- a qemu-system whose own command line carries
# this port, left behind by an interrupted run -- is reaped; anything else
# is reported and left alone.
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports SERIAL_PORT QMP_PORT NETDEV_LOCAL_PORT \
    NETDEV_REMOTE_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "$RUN_LABEL" \
    "tcp:$SERIAL_PORT" "tcp:$QMP_PORT" "udp:$NETDEV_LOCAL_PORT" \
    "udp:$NETDEV_REMOTE_PORT" || exit 1
if [ ! -f "$ELF" ]; then
    echo "error: kernel ELF not found: $ELF" >&2
    exit 1
fi

echo "[$RUN_LABEL] booting $(basename "$ELF") under QEMU"
# This kernel's fn main() never exits (a final `while (true) {}` park,
# same as RPi5's), so QEMU is backgrounded and killed once the boot's own
# final marker appears -- there is no clean-exit signal to wait for. It
# also has to be backgrounded regardless, so the host-side network peer
# below can talk to it while it runs.  Do not let the guest start until the
# capture client owns the UART: with wait=off, a fast boot can emit early
# self-test evidence before run_kernel_uart_driver.py connects.
. "$REPO_ROOT/scripts/vcpu_lease.sh"
# GitHub issue #719: the common smp_bringup view is the four-core one the
# board shows. A guest given fewer vCPUs (CI may set TAKIBI_QEMU_SMP=2)
# answers the missing cores as not present, so its expectation is derived
# from the core count; at four it is byte-identical to the common file.
qemu_smp_bringup_expected() {
    local n core cpus
    n="$(qemu_online_core_count)"
    for core in 1 2 3; do
        if [ "$core" -lt "$n" ]; then
            echo "smp bringup: core$core psci+el1+takibi+own-timer ok"
        else
            echo "smp bringup: core$core not present"
        fi
    done
    cpus="$(qemu_online_cpus_csv)"
    echo "smp bringup: a user process ran on cpus=$cpus"
}
qemu_smp_bringup_expected >"$EXPECTED_VIEW_DIR/smp_bringup.expected"
# GitHub issue #848: every online peer writes the peer log probe's lines and
# the peer console probe's records, in core order. Derived the same way: at
# four cores both are byte-identical to the common files.
qemu_peer_probe_expected() {
    local n
    n="$(qemu_online_core_count)"
    awk -v n="$n" 'match($0, /cpu[0-9]+ peer log probe/) {
            if (substr($0, RSTART + 3, RLENGTH - 18) + 0 >= n) next
        } { print }' "$COMMON_VIEW_DIR/dmesg.expected" \
        >"$EXPECTED_VIEW_DIR/dmesg.expected"
    awk -v n="$n" 'NR <= 4 * (n - 1)' "$COMMON_VIEW_DIR/peer_console.expected" \
        >"$EXPECTED_VIEW_DIR/peer_console.expected"
}
qemu_peer_probe_expected
# GitHub issue #965: KERNEL_QEMU_TRACE_FROM_BOOT=on boots the suite with the
# lifecycle trace recording from main on (kernelcheck-qemu-debug-main sets
# it); =fail_after_exec is its negative control, which must fail. The guest
# starts halted on a GDB stub, scripts/kernel_trace_from_boot.py sets the
# switches at main and detaches, and after the stop marker reads them back.
TRACE_FROM_BOOT="${KERNEL_QEMU_TRACE_FROM_BOOT:-}"
trace_qemu_args=()
TRACE_SOCKET_DIR=""
case "$TRACE_FROM_BOOT" in
    '') ;;
    on|fail_after_exec)
        # A Unix socket address holds 107 bytes; the artifact path may not.
        TRACE_SOCKET_DIR="$(mktemp -d /tmp/tk-trace.XXXXXX)"
        TRACE_SOCKET="$TRACE_SOCKET_DIR/gdb"
        TRACE_LOG="$ARTIFACT_DIR/trace-from-boot.log"
        rm -f "$TRACE_LOG"
        trace_qemu_args=(-S -gdb "unix:$TRACE_SOCKET,server=on,wait=off")
        ;;
    *)
        echo "error: KERNEL_QEMU_TRACE_FROM_BOOT must be on or fail_after_exec, not '$TRACE_FROM_BOOT'" >&2
        exit 2
        ;;
esac
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" ${trace_qemu_args[@]+"${trace_qemu_args[@]}"} \
    -name debug-threads=on \
    -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 -display none -monitor none \
    -qmp "tcp:127.0.0.1:$QMP_PORT,server=on,wait=off" \
    -chardev "socket,id=debug_uart,host=127.0.0.1,port=$SERIAL_PORT,server=on,wait=on" \
    -serial chardev:debug_uart \
    -drive "file=$QEMU_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -netdev "dgram,id=net0,local.type=inet,local.host=127.0.0.1,local.port=$NETDEV_LOCAL_PORT,remote.type=inet,remote.host=127.0.0.1,remote.port=$NETDEV_REMOTE_PORT" \
    -device virtio-net-device,netdev=net0,mac=02:00:20:00:00:02,csum=off,guest_csum=off,gso=off,guest_tso4=off,guest_tso6=off,guest_ufo=off,guest_uso4=off,guest_uso6=off,mrg_rxbuf=off,ctrl_vq=off,mq=off,indirect_desc=off,event_idx=off \
    -kernel "$ELF" >"$ARTIFACT_DIR/qemu.log" 2>&1 &
QEMU_PID=$!
# GitHub issue #1946: per-thread host scheduling of this QEMU (vCPU threads
# are named "CPU <n>/TCG" by debug-threads=on), sampled for the whole boot
# into the artifact directory, so the failure archive can tell a vCPU thread
# the host did not run from a guest whose GIC did not deliver its tick. It
# never decides the verdict; it ends by itself when QEMU exits. It runs at
# nice 19 and every 200 ms so it cannot take CPU time from the vCPU threads
# that the guest's tick-bounded contention views depend on (land queue 71
# failed console_contention once with this capture at 100 ms, default nice).
nice -n 19 python3 "$REPO_ROOT/scripts/qemu_vcpu_schedstat.py" "$QEMU_PID" \
    "$ARTIFACT_DIR/vcpu-schedstat.log" --interval 0.2 &
SCHEDSTAT_PID=$!
stop_qemu() {
    if [ -n "${QEMU_PID:-}" ]; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
        QEMU_PID=""
    fi
    if [ -n "${SCHEDSTAT_PID:-}" ]; then
        kill "$SCHEDSTAT_PID" 2>/dev/null || true
        wait "$SCHEDSTAT_PID" 2>/dev/null || true
        SCHEDSTAT_PID=""
    fi
}
# GitHub issues #233/#488: keep a failing run's whole capture. The QEMU
# lane had none of this, and an intermittent `records MISSING` failure
# (#488) had its uart.log overwritten by the next run twice before the
# diagnosis got hold of one. Armed for the WHOLE script, not just the view
# comparison, so a failure that stops earlier still leaves evidence.
archive_reason=""
archive_on_failure() {
    local status="$1"
    if [ "$status" -ne 0 ]; then
        bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-hwtest-qemu-failures" \
            "${archive_reason:-exit status $status}" || true
        # This is the stopped disk copied into the failure archive above.
        # A missing or unreadable operation log must not replace the verdict.
        if [ "$EXT2_EQ" = on ] && [ -f "$QEMU_EXT2_IMAGE" ]; then
            local eq_tail
            if eq_tail=$(debugfs -R 'cat /eq-log' "$QEMU_EXT2_IMAGE" 2>/dev/null | tail -n 12) &&
                    [ -n "$eq_tail" ]; then
                printf 'ext2-eq: retained /eq-log tail:\n%s\n' "$eq_tail" >&2
            fi
        fi
    fi
}
cleanup_and_archive() {
    local status=$?
    stop_qemu
    [ -z "$TRACE_SOCKET_DIR" ] || rm -rf "$TRACE_SOCKET_DIR"
    archive_on_failure "$status"
    return "$status"
}
trap cleanup_and_archive EXIT
trap 'stop_qemu; exit 130' INT TERM HUP

python3 "$REPO_ROOT/scripts/run_kernel_uart_driver.py" \
    --port "socket://127.0.0.1:$SERIAL_PORT" --log "$UART_LOG" \
    --timing-log "$UART_TIMING_LOG" \
    --postmortem-log "$ARTIFACT_DIR/ddb-postmortem.log" \
    --virtio-timeout-postmortem \
    --qmp-port "$QMP_PORT" \
    --console-elf "$ELF" --console-log "$ARTIFACT_DIR/console-state.log" \
    --stdin "$ASH_DIR/ash.stdin" --expected "$ASH_DIR/ash.expected" \
    --timeout "$TIMEOUT_SECS" --ceiling "$CEILING_SECS" --max-bytes "$MAX_BYTES" \
    --stop-marker 'peer user console: record=17/17 xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' \
    --interactive-httpd-listener-file "$INTERACTIVE_HTTPD_LISTENER" \
    --foreground-httpd-listener-file "$FOREGROUND_HTTPD_LISTENER" \
    --init-listener-file "$INIT_LISTENER" \
    --network-ready-file "$NETWORK_READY" \
    --interactive-httpd-ready-file "$INTERACTIVE_HTTPD_READY" \
    --interactive-httpd-done-file "$INTERACTIVE_HTTPD_DONE" \
    --httpd-peer-guard-file "$HTTPD_GUARD_FILE" \
    --postmortem-request-file "$POSTMORTEM_REQUEST" \
    --peer-tty --peer-settings --terminal-read-rows \
    --workload-marker 'workload: busy pair done' \
    --validate-ash &
uart_driver_pid=$!
trace_arm_pid=""
if [ -n "$TRACE_FROM_BOOT" ]; then
    trace_arm_flags=()
    [ "$TRACE_FROM_BOOT" != fail_after_exec ] ||
        trace_arm_flags=(--fail-after-exec)
    python3 "$REPO_ROOT/scripts/kernel_trace_from_boot.py" arm \
        --elf "$ELF" --socket "$TRACE_SOCKET" --log "$TRACE_LOG" \
        ${trace_arm_flags[@]+"${trace_arm_flags[@]}"} &
    trace_arm_pid=$!
fi

# Host-side peer: drives ARP, ICMP, and the full TCP handshake/echo/close/
# reconnect sequence kernel_tcp_echo_check() counts before returning
# Verified. UART markers gate the link and init listener before the peer
# spends its protocol retry budgets. A peer failure is reported but not fatal on its
# own -- the view diff below is the real verdict, and letting it run gives
# a much more useful failure (which exact boot-log line is missing) than
# aborting here would.
echo "[$RUN_LABEL] driving host-side network peer (ARP/ICMP/TCP)"
peer_status=0
# Stay idle beyond kernel_tcp_accept_begin()'s 30-second handshake deadline
# before the final request phase. A blocking accept must still be waiting:
# exposing that internal deadline as EAGAIN used to terminate BusyBox HTTPd.
KERNEL_HTTPD_IDLE_SECONDS=31 \
timeout "$CEILING_SECS" python3 -u "$REPO_ROOT/scripts/kernel_net_test.py" \
    "$NETDEV_LOCAL_PORT" "$NETDEV_REMOTE_PORT" \
    --interactive-ready-file "$INTERACTIVE_HTTPD_LISTENER" \
    --httpd-peer-guard-file "$HTTPD_GUARD_FILE" \
    --postmortem-request-file "$POSTMORTEM_REQUEST" \
    --daemon-ready-file "$FOREGROUND_HTTPD_LISTENER" \
    --init-ready-file "$INIT_LISTENER" \
    --uart-progress-file "$UART_LOG" \
    --network-ready-file "$NETWORK_READY" \
    >"$PEER_LOG" 2>&1 &
peer_pid=$!
signature_stop_pid=""
if [ -n "$STOP_AT_SIGNATURE" ]; then
    python3 "$REPO_ROOT/scripts/uart_signature_stop.py" "$UART_LOG" \
        "$STOP_AT_SIGNATURE" "$SIGNATURE_STOP_LINE" "$uart_driver_pid" \
        "$QEMU_PID" "$peer_pid" "$uart_driver_pid" &
    signature_stop_pid=$!
fi
wait "$peer_pid" || peer_status=$?
if [ "$peer_status" -eq 0 ]; then
    sed 's/^/  /' "$PEER_LOG"
fi

interactive_peer_status=$peer_status
touch "$INTERACTIVE_HTTPD_DONE"
uart_driver_status=0
wait "$uart_driver_pid" || uart_driver_status=$?
uart_driver_pid=""
trace_status=0
if [ -n "$trace_arm_pid" ]; then
    wait "$trace_arm_pid" || trace_status=$?
    if [ "$trace_status" -eq 0 ]; then
        python3 "$REPO_ROOT/scripts/kernel_trace_from_boot.py" verify \
            --elf "$ELF" --socket "$TRACE_SOCKET" --log "$TRACE_LOG" ||
            trace_status=$?
    fi
fi
stop_qemu
if [ -n "$signature_stop_pid" ]; then
    wait "$signature_stop_pid" || true
fi
if [ -s "$SIGNATURE_STOP_LINE" ]; then
    # GitHub issue #1802: the reverted kernel showed its signature; the rest
    # of the suite was not run, and the run fails as a reverted run must.
    echo "[$RUN_LABEL] stopped at the signature: $(cat "$SIGNATURE_STOP_LINE")" >&2
    exit 1
fi
# QEMU is down, but the archive trap stays: every failure below this line
# is a view or an integration mismatch, which is exactly what somebody
# needs the raw capture for.
trap 'archive_on_failure $?' EXIT
trap - INT TERM HUP

# Decode the first EL0 fixture assertion before reporting downstream
# failures. A passing peer has already printed its unchanged transcript.
if [ -s "$UART_LOG" ]; then
    python3 "$REPO_ROOT/scripts/decode_srcloc.py" \
        --facts-dir "$REPO_ROOT/kernel/build/rpi5" --default user_payload_tkb \
        --log "$UART_LOG" --first-user-payload-failure
fi
if [ "$peer_status" -ne 0 ]; then
    sed 's/^/  /' "$PEER_LOG"
    echo "[$RUN_LABEL] host-side network peer reported failure (status $peer_status)" >&2
fi

if [ ! -s "$UART_LOG" ]; then
    # A launcher refusal is host evidence, not a missing kernel view (#1482).
    if [ -s "$ARTIFACT_DIR/qemu.log" ]; then
        echo "[$RUN_LABEL] QEMU launch/output:" >&2
        cat "$ARTIFACT_DIR/qemu.log" >&2
    fi
    if [ "$uart_driver_status" -ne 0 ]; then
        echo "[$RUN_LABEL] UART driver failed (status $uart_driver_status); no capture from this attempt" >&2
    fi
    # GitHub issue #407: an empty UART log means the guest said nothing,
    # which is a claim about the KERNEL -- so only make it when the host
    # side actually got to ask. If the peer above failed too, it is the
    # more likely cause and the one to read first: a lane whose peer
    # cannot start never gets far enough to learn anything about the
    # guest.
    if [ "$peer_status" -ne 0 ]; then
        echo "error: no UART output captured, and the host-side peer above failed too -- read the peer's error first; this says nothing about the kernel" >&2
    elif [ "$uart_driver_status" -ne 0 ]; then
        echo "error: UART capture failed before any output -- read the launch and connection errors above; this says nothing about the kernel" >&2
    else
        echo "error: no UART output captured -- kernel did not boot" >&2
    fi
    exit 1
fi
kernel_views_normalize "$UART_LOG"

# GitHub issue #1209: name init.sh's own failure first; the verdicts that
# follow are about steps it never reached. Prints only; decides nothing.
python3 "$REPO_ROOT/scripts/kernel_init_failure.py" "$UART_LOG"
python3 "$REPO_ROOT/scripts/validate_kernel_dmesg_timestamps.py" "$UART_LOG" \
    --timing-log "$UART_TIMING_LOG" \
    --timing-profile "${KERNEL_QEMU_TIMING_PROFILE:-local}" \
    --boot-duration-mode "${KERNEL_QEMU_BOOT_DURATION_MODE:-report}"
# GitHub issue #606: /bin/protocol-trace's window of the stack-ownership
# protocol, checked by TLC against kernel/models/StackOwnershipTrace.tla.
python3 "$REPO_ROOT/scripts/validate_protocol_trace.py" "$UART_LOG"
# GitHub issue #656: the log ring's window that follows it, checked by TLC
# against kernel/models/LogRing.tla through LogRingTrace.tla.
python3 "$REPO_ROOT/scripts/validate_log_ring_trace.py" "$UART_LOG"
# GitHub issue #958: the longest IRQ-masked span per lock class since boot,
# from the boot report's standing sampler, symbolized against the ELF.
python3 "$REPO_ROOT/scripts/report_irqsoff_spans.py" "$UART_LOG" \
    --elf "$ELF" --label "$RUN_LABEL"

views_status=0
kernel_views_compare "$RUN_LABEL" "$ARTIFACT_DIR" "$UART_LOG.normalized" \
    "$COMMON_VIEW_DIR" "$VIEW_DIR" "$EXPECTED_VIEW_DIR" || views_status=$?
view_count="$kernel_views_passed"
if [ "$views_status" -eq 2 ]; then
    exit 1
fi
if [ "$views_status" -ne 0 ]; then
    echo "FAIL $RUN_LABEL views:$kernel_views_failed" >&2
    echo "artifacts: $ARTIFACT_DIR" >&2
    archive_reason="failing views:$kernel_views_failed"
    exit 1
fi

if [ "$interactive_peer_status" -ne 0 ] ||
        [ "$uart_driver_status" -ne 0 ]; then
    echo "FAIL $RUN_LABEL: init-managed HTTPd integration failed" >&2
    echo "artifacts: $ARTIFACT_DIR" >&2
    exit 1
fi

# GitHub issue #537: the kernel writes ext2 directory structure -- record
# lengths, dead records, a grown block, i_size and i_blocks -- and reading it
# back through the same code that wrote it cannot judge whether it is ext2.
# The disk this lane handed QEMU is a file, so the host's own e2fsck reads
# what the guest left on it (scripts/ext2_postcheck.py, #1033: also the free
# counters against the bitmaps and the known divergences). /etc is asserted
# grown, and /etc/moved and /kept -- made through mkdirat and kept, /etc/moved
# being /etc/made after its renameat -- asserted present, so the check is
# known to be reading the structure it exists for rather than passing an
# untouched image. In the comparing boots /etc/init.sh also grows /grow to a
# thirteenth block, which must be named through the singly-indirect block
# (#968, #1085).
grow_fact=""
if [ "$EXT2_EQ" = on ]; then grow_fact="--indirect-dir /grow"; fi
# shellcheck disable=SC2086 # grow_fact is zero or two words
if ! python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "$RUN_LABEL" \
        --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_DIR" \
        --uart-log "$UART_LOG" --grown-dir /etc $grow_fact \
        --dir /etc/moved --dir /kept; then
    echo "FAIL $RUN_LABEL: the guest's ext2 disk failed its postcheck" >&2
    archive_reason="ext2 postcheck"
    exit 1
fi

# GitHub issue #1034: ext2 equivalence, tier B. The ash fixture ran the rows
# of kernel/tests/ext2_eq/ops.eq on this disk; host Linux runs the same
# script (qemu-aarch64 user mode, the same BusyBox), libext2fs writes the
# tree it left onto a pristine image, and the two disks are compared
# logically, row by row, each row's outcome against the one ops.eq records.
if [ "$EXT2_EQ" = on ]; then
    python3 "$REPO_ROOT/scripts/ext2_eq.py" replay "$REPO_ROOT/kernel/tests/ext2_eq/ops.eq" \
        "$REPO_ROOT/kernel/build/user/busybox-static" "$EXT2_IMAGE" "$ARTIFACT_DIR/ext2-eq-host.img"
    if ! python3 "$REPO_ROOT/scripts/ext2_eq.py" compare "$REPO_ROOT/kernel/tests/ext2_eq/ops.eq" \
            "$REPO_ROOT/kernel/tests/ext2_eq/host.expected" "$QEMU_EXT2_IMAGE" \
            "$ARTIFACT_DIR/ext2-eq-host.img" >"$ARTIFACT_DIR/ext2-eq.log" 2>&1; then
        sed 's/^/  /' "$ARTIFACT_DIR/ext2-eq.log" >&2
        echo "FAIL $RUN_LABEL: ext2 equivalence rows (kernel/tests/ext2_eq/ops.eq)" >&2
        archive_reason="ext2 equivalence"
        exit 1
    fi
    tail -n 1 "$ARTIFACT_DIR/ext2-eq.log"
fi

python3 "$REPO_ROOT/scripts/profile_kernel_workload.py" collect \
    --uart-log "$UART_LOG" --output "$ARTIFACT_DIR/busy-pair-profile.json" \
    --target qemu

# GitHub issue #503: what one move between cores costs, from /bin/movecost's
# PMU event-counter records. The collector refuses a lost pass, a round that
# did not move, and a record with no cycles; QEMU is not the authority on the number.
python3 "$REPO_ROOT/scripts/profile_kernel_workload.py" move-cost \
    --uart-log "$UART_LOG" --output "$ARTIFACT_DIR/move-cost.json" \
    --target qemu

# GitHub issue #501: validate the bounded off-CPU records and export standard
# Perfetto trace-event JSON. These six kinds are the part of the general
# timeline vocabulary the named CPU-bound workload must actually exercise.
python3 "$REPO_ROOT/scripts/profile_kernel_workload.py" timeline \
    --uart-log "$UART_LOG" \
    --output "$ARTIFACT_DIR/busy-pair-perfetto.json" --target qemu \
    --require-kind schedule-out --require-kind schedule-in \
    --require-kind syscall-enter --require-kind syscall-exit \
    --require-kind irq-enter --require-kind irq-exit

# GitHub issue #500: the flat PC samples the same interval collected. The
# collector is the assertion, not a convenience: it refuses a missing,
# duplicated, or out-of-order record, a lost total that does not add up, and
# -- with --min-samples -- a boot where the PMU source never fired at all.
# llvm-addr2line-20 rather than the host addr2line: this ELF is AArch64 and
# the stock binutils build here is x86-64 only, the same reason
# gdb-multiarch is required elsewhere.
python3 "$REPO_ROOT/scripts/profile_kernel_samples.py" \
    --uart-log "$UART_LOG" \
    --output "$ARTIFACT_DIR/busy-pair-flat-pc.json" \
    --kernel-elf "$ELF" --target qemu --min-samples 1 \
    --symbolizer llvm-addr2line-20 \
    --commit "$(git -C "$REPO_ROOT" rev-parse HEAD)"

if [ "$trace_status" -ne 0 ]; then
    echo "FAIL $RUN_LABEL: the lifecycle trace was not on for the whole suite" >&2
    archive_reason="trace from boot"
    exit 1
fi

echo "PASS $RUN_LABEL ($view_count views, one boot${TRACE_FROM_BOOT:+, trace from boot})"
